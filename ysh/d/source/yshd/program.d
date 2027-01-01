module yshd.program;

import yshd.glob_replace : GlobReplacer, GlobReplaceMode;
import std.algorithm : sort, endsWith;
import std.bigint : BigInt;
import std.conv : to, ConvException;
import std.file : FileException, chdir, read;
import std.exception : ErrnoException;
import std.format : format;
import std.stdio : File;
import std.string : indexOf, join, lastIndexOf, strip, startsWith;

import yshd.command : Mutation, VarDecl, executeMutation, executeVarDecl;
import yshd.command_spans : CommandSpans, FieldSpan;
import yshd.command_lookup : BuiltinKind, builtinKind, hasProcedure,
    resolveCommand, executablePaths, printResolution;
import yshd.arith : ShellArithmetic, shellArithmeticEnd, parseShellArithmetic,
    parseShellArithmeticFor, parseShellArithmeticSlice, evaluateShellArithmetic, evaluateShellIndex;
import yshd.expr : AssignmentScope, ParseError, evaluate, validateExpression, evaluateTestList, validateTestList,
    validateAssignmentTarget, parseTypedArguments, expressionAtomEnd, ParsedArguments, EvaluatedArguments,
    parseSyntaxExpression, SyntaxExpressionMode;
import yshd.func_proc : FunctionParameter, FunctionReturn, ProcReturn, YshFunction, YshProc, ProcSignature,
    ProcDocumentation;
import yshd.io_ysh : WriteEncoding, encodeDataValue, renderEcho,
    renderWrite, spliceArray, DataEncodeError, dataOptions;
import yshd.io_stream : openNoclobberOutput, openReadWriteRedirect;
import yshd.pretty : prettyValue, prettyCell, asdlValue, terminalWidth, formatSyntaxTree;
import yshd.syntax_tree : SyntaxNode, SyntaxField, completeSyntax, syntaxCommandList, syntaxOperators,
    syntaxSentence, syntaxWord, syntaxHereDocumentInput, syntaxRedirectedCommand, SyntaxShellBinding,
    SyntaxTilde, SyntaxWordMode, syntaxBoundCommand, literalId, parameterNameId, syntaxBareParameter, syntaxAnsiQuoted,
    syntaxDoubleQuoted, syntaxQuotedParameterWord, syntaxConditionalWord, conditionalOperatorId;
import yshd.lexer : LexError, Lexer, Token, TokenKind, HereDocument, HereDocumentPreview, readBacktickCommand,
    HereDocumentPolicy, ExpressionHereDocumentError, expressionHereDocument, missingHereDocument, ParameterWordMode,
    isPipelineOperator, isRedirectOperator;
import yshd.process : runExternal, execExternal, runPipeline, runSourcePipeline, runSourceJob, captureSourceOutput,
    ProcessSubstitutionScope, openHereInput, finishHereInputs;
import yshd.jobs : HereInputWriter;
import yshd.state : Memory, ReturnMode, Frame, Cell, DescriptorScope, ShellArgumentFrame, NameRefFlag,
    DeclarationScope, SourceGap, SourcePosition, isDebugShellArray;
import yshd.source_report : formatSourceDiagnostic, formatSourcePrefix, reportSourceError;
import yshd.source_rewrite : SourceRewrite, RewriteWord, QuotedRewritePart, QuotedRewriteKind;
import yshd.source_tokens : SourceTokenReport, SourceTokenTape, emptySourceTokenReport;
import yshd.crash_dump : recordCrash;
import yshd.options : ShellOptions, SpliceSyntax;
import yshd.trace : TraceScope, TraceProcessKind, maybeShellQuote;
import yshd.completion : CompletionSpec, CompletionRequest, CompletionOptions, CompletionAction;
import yshd.var_check : VariableChecker, DefinitionKind;
import yshd.eval_scope : EvalOptions, withEvalBindings;
import yshd.dirs : setDirectory, popDirectory, physicalDirectory, runDirectoryBuiltin;
import yshd.pattern : ShellWord, extendedGlobSupported, matchesShellPattern;
import yshd.tilde : evaluateTilde, tildeUserByte;
import yshd.braces : BraceWord, BraceWordPart, detectBraceWord, lastBraceRangeStart;
import yshd.bracket : unaryTestOperators, fileBinaryOperators, evaluateUnaryTest,
    evaluateFileComparison;
import yshd.eggex : Eggex, parseEggex;
import yshd.value : Value, ValueKind, YshDict, UsageError, FatalRuntimeError, UnsetVariableError,
    SourceErrorSpan, StructuredError, YshError, YshTypeError, ClosedDescriptorError, WordExpansionFailure, kindName,
    stringify, toBool, exactlyEqual, shellArrayKeys, shellArrayValues;

private class IfCommand {
    Token keyword;
    bool legacySyntax;
    string conditionSource;
    bool expressionCondition;
    string thenSource;
    string elseSource;
    IfCommand elseIf;
    bool hasElse;
}

private struct ShellFunctionDefinition {
    string name;
    string body;
    bool explicitKeyword;
    ProcDocumentation documentation;
    size_t endOffset;
    size_t nameOffset;
    size_t bodyOffset;
    string reflectionSource;
    HereDocument[] pendingDocuments;
}

private HereDocument[] shiftedDocuments(HereDocument[] documents, size_t offset) {
    auto shifted = documents.dup;
    foreach (ref document; shifted) {
        document.operatorOffset += offset;
        document.wordEnd += offset;
        document.bodyStart += offset;
        document.endOffset += offset;
    }
    return shifted;
}

private struct ForCommand {
    string[] names;
    string[] wordSources;
    string iterableSource;
    string bodySource;
    bool expressionIterable;
    bool implicitArguments;
    bool legacySyntax;
    ShellArithmetic arithmeticInit, arithmeticCondition, arithmeticStep;
    SyntaxNode[] syntaxWords;
    Token syntaxSemicolon;
    size_t braceStart;
}

private struct WhileCommand {
    string conditionSource;
    string bodySource;
    bool expressionCondition;
    bool negated;
    bool legacySyntax;
    size_t braceStart;
}

private bool completeCommandWord(string source, Token token) {
    auto end = token.offset + token.text.length;
    return end == source.length || " \t\r\n;|&()<>".indexOf(source[end]) >= 0;
}

private bool atGreaseConditionalBracket(string source, Token token, string bracket) {
    return token.kind == TokenKind.name && token.text == bracket && completeCommandWord(source, token);
}

private bool redirectsBothOutputs(TokenKind kind) {
    return kind == TokenKind.ampGreater || kind == TokenKind.ampShiftRight;
}

private bool needsRedirectPath(TokenKind kind) {
    return redirectsBothOutputs(kind) || kind == TokenKind.lessGreater;
}

private bool touchesRedirect(string source, size_t end, size_t redirect) {
    while (end + 1 < redirect && source[end .. end + 2] == "\\\n") end += 2;
    return end == redirect;
}

private bool isProcessSubstitution(TokenKind kind) {
    return kind == TokenKind.processSubIn || kind == TokenKind.processSubOut;
}

private enum commandSubOption = ShellOptions.number("_allow_command_sub");
private enum processSubOption = ShellOptions.number("_allow_process_sub");

// core/state.py:ctx_AssignBuiltin masks captures only while an assignment
// builtin's RHS is expanded, independent of the ordinary command status.
private struct AssignmentCaptureScope {
    private Memory mem;
    private size_t[2] options = [commandSubOption, processSubOption];

    this(Memory mem) {
        if (mem is null || !mem.options.get("strict_errexit")) return;
        this.mem = mem;
        mem.options.push(options[], false);
    }

    ~this() {
        if (mem !is null) mem.options.pop(options[]);
    }
}

// Adjacent opening parentheses are arithmetic only when the matching
// closing parentheses are adjacent. Otherwise the inner command can end
// before the rest of the outer subshell, for example ((echo a) | cat).
private size_t arithmeticCommandEnd(string source, size_t start) {
    if (!source[start .. $].startsWith("((")) return 0;
    try return shellArithmeticEnd(source, start);
    catch (ParseError error) { return 0; }
}

private size_t timeKeywordEnd(string source, Token token) {
    if (token.kind != TokenKind.name || token.text != "time") return 0;
    auto end = token.offset + token.text.length;
    while (end + 1 < source.length && source[end .. end + 2] == "\\\n") end += 2;
    // Braces are ordinary bytes inside a shell word; only a separate brace
    // starts a compound command. Backslash-newline does not quote a keyword.
    return end == source.length || " \t\r\n;|&()<>".indexOf(source[end]) >= 0 ? end : 0;
}

private string literalBlockCode(size_t column, string body) {
    // SnipCodeString(inclusive=False) pads through the opening brace.
    auto prefix = new char[column + 1];
    prefix[] = ' ';
    return cast(string)(prefix ~ body);
}

class YshCommand {
    string source;
    Frame captured;
    Frame moduleFrame;
    bool attributeScope;
    bool multiline;
    SpliceSyntax spliceSyntax;
    private HereDocumentPolicy hereDocumentPolicy;
    private bool hasLiteralSource;
    private SourcePosition literalStart;
    private string literalSource;
    this(string source, Memory mem, bool attributeScope = false, bool multiline = false,
            const SpliceSyntax* spliceSyntax = null, HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow) {
        this(source, mem.currentFrame, mem.globalFrame, attributeScope, multiline,
            spliceSyntax is null ? mem.options.spliceSyntax() : *spliceSyntax, hereDocumentPolicy);
    }
    private this(string source, Frame captured, Frame moduleFrame, bool attributeScope, bool multiline,
            SpliceSyntax spliceSyntax, HereDocumentPolicy hereDocumentPolicy) {
        this.source = source;
        this.captured = captured;
        this.moduleFrame = moduleFrame;
        this.attributeScope = attributeScope;
        this.multiline = multiline;
        this.spliceSyntax = spliceSyntax;
        this.hereDocumentPolicy = hereDocumentPolicy;
    }
    // A Command already carries its module and parser context. Rebind only
    // its lexical environment, retaining live cells and leaving aliases alone.
    YshCommand bindFrame(Frame frame) {
        auto bound = new YshCommand(source, frame, moduleFrame, attributeScope, multiline,
            spliceSyntax, hereDocumentPolicy);
        if (hasLiteralSource) bound.retainLiteralSource(literalStart, literalSource);
        return bound;
    }
    private void retainLiteralSource(SourcePosition start, string code) {
        hasLiteralSource = true;
        literalStart = start;
        literalSource = code;
    }
    @property bool isLiteralBlock() const { return hasLiteralSource; }

    Value sourceCode() const {
        if (!hasLiteralSource) return Value.nullValue();
        auto position = literalStart;
        auto result = new YshDict();
        result.set("location_str", Value.str(position.label));
        result.set("location_start_line", Value.integer(position.line));
        result.set("code_str", Value.str(literalBlockCode(position.column, literalSource)));
        return Value.dictRef(result);
    }
    int eval(Memory mem) {
        evalValue(mem);
        return mem.lastStatus;
    }
    Value evalValue(Memory mem, EvalOptions options = EvalOptions.init) {
        auto previousGlobal = mem.setActiveGlobalFrame(moduleFrame);
        Frame frame;
        if (options.inCapturedFrame) { frame = captured; mem.pushFrame(frame); }
        else frame = mem.pushEnclosed(captured);
        scope (exit) { mem.popFrame(); mem.setActiveGlobalFrame(previousGlobal); }
        withEvalBindings(mem, options, () { evalInCurrentFrame(mem); return Value.nullValue(); });
        if (!options.toDict) return Value.nullValue();
        auto dictionary = new YshDict();
        foreach (name, cell; frame.cells) if (!name.endsWith("_")) dictionary.set(name, cell.value);
        return Value.dictRef(dictionary);
    }
    int evalInCurrentFrame(Memory mem) {
        executeProgram(source, mem, attributeScope, multiline, null, false, &spliceSyntax, false, hereDocumentPolicy);
        return mem.lastStatus;
    }
}

private enum ConditionKind { word, unary, binary, negate, conjunction, disjunction }
private enum QuoteContext { doubleQuoted, parameter, hereDocument, plugin, expression, templateText }
private enum WordUse { argument, command, assignmentBuiltin }
private enum TildeMode { leading, assignment, literal }

/// Retained shell conditions are command ASTs. Their words stay unevaluated
/// until the selected logical operand runs, including substitutions.
private class ShellCondition {
    ConditionKind kind;
    string operation;
    string firstWord;
    string secondWord;
    ShellCondition first;
    ShellCondition second;
    SyntaxNode syntax;
    this(ConditionKind kind) { this.kind = kind; }

    bool eval(Memory mem, const SpliceSyntax* spliceSyntax) {
        final switch (kind) {
        case ConditionKind.negate: return !first.eval(mem, spliceSyntax);
        case ConditionKind.conjunction: return first.eval(mem, spliceSyntax) && second.eval(mem, spliceSyntax);
        case ConditionKind.disjunction: return first.eval(mem, spliceSyntax) || second.eval(mem, spliceSyntax);
        case ConditionKind.word: return conditionWord(firstWord, mem, spliceSyntax).text().length != 0;
        case ConditionKind.unary:
            auto value = conditionWord(firstWord, mem, spliceSyntax).text();
            if (operation != "-n" && operation != "-z" && operation != "-v" &&
                    operation != "-o" && operation != "-R")
                mem.requireImpure("File tests");
            try { return evaluateUnaryTest(operation, value, mem); }
            catch (FatalRuntimeError error) {
                const bracket = firstWord.indexOf('[');
                error.locate(firstWord, 0, operation == "-v" && bracket > 0 ? cast(size_t)bracket : 1);
                throw error;
            }
        case ConditionKind.binary:
            auto left = conditionWord(firstWord, mem, spliceSyntax).text();
            auto right = conditionWord(secondWord, mem, spliceSyntax, operation == "=~");
            if (operation == "=~") {
                import yshd.eggex : searchEre;
                import yshd.libc_patterns : REG_ICASE;
                auto flags = mem.options.get("nocasematch") ? REG_ICASE : 0;
                mem.regexMatch = searchEre(right.erePattern(), flags, left);
                return mem.regexMatch !is null;
            }
            if (operation == "=" || operation == "==" || operation == "!=")
                return matchesShellPattern(right, left, mem.options.get("nocasematch")) == (operation != "!=");
            auto text = right.text();
            if (operation == "<") return left < text;
            if (operation == ">") return left > text;
            foreach (candidate; fileBinaryOperators) {
                if (operation != candidate) continue;
                mem.requireImpure("File tests");
                return evaluateFileComparison(operation, left, text);
            }
            auto a = evaluateShellArithmetic(left, mem);
            auto b = evaluateShellArithmetic(text, mem);
            switch (operation) {
            case "-eq": return a == b;
            case "-ne": return a != b;
            case "-lt": return a < b;
            case "-le": return a <= b;
            case "-gt": return a > b;
            case "-ge": return a >= b;
            default: throw new UsageError("Untranslated shell condition " ~ operation);
            }
        }
    }
}

private ShellWord conditionWord(string source, Memory mem, const SpliceSyntax* spliceSyntax,
        bool regex = false) {
    auto parser = new ProgramParser(source, false, ReturnMode.shell, true, mem.options,
        null, false, false, spliceSyntax, !regex);
    auto result = parser.readConditionalOperand(mem, regex);
    if (parser.current_.kind != TokenKind.eof) throw new ParseError("Unexpected conditional word input");
    return result;
}

private enum CasePatternKind { words, expressions, eggex, otherwise }
private enum CaseTerminator { stop, fallThrough, retest }
private struct CaseArm {
    CasePatternKind kind;
    string[] patterns;
    Eggex regex;
    string body;
    CaseTerminator terminator;
}

private Token nextCommandToken(Lexer lexer, SpliceSyntax spliceSyntax, string source) {
    auto token = lexer.next(&spliceSyntax);
    if (token.kind == TokenKind.dollar && source[token.offset .. $].startsWith("${")) {
        // A parameter argument has its own lexical mode. Its literal pipes,
        // redirects and parentheses are not enclosing command operators.
        try {
            auto close = lexer.bracedParameterClose(token.offset + 1, false, &spliceSyntax);
            lexer.skipScalarExpansion(close + 1);
        }
        catch (ExpressionHereDocumentError error) { throw error; }
        catch (YshError error) {
            lexer.previewParameterCapture(token.offset + 2, false, &spliceSyntax);
            lexer.skipScalarExpansion(source.length);
            throw new ParseError(error.msg);
        }
    }
    if (token.kind == TokenKind.at && !spliceSyntax.enabled && lexer.canOpenLeadingAtExtendedGlob)
        return lexer.openLeadingAtExtendedGlob();
    return token;
}

private bool opensExpressionCommandFragment(Token token, string source) {
    return (token.kind == TokenKind.dollar || token.kind == TokenKind.at || token.kind == TokenKind.caret) &&
        token.offset + 1 < source.length && source[token.offset + 1] == '(';
}

package enum CommandFragmentKind { none, shell, expression, arithmetic }

package CommandFragmentKind commandFragmentKind(Lexer lexer, Token token, string source,
        SpliceSyntax spliceSyntax, bool atomExpected) {
    if (isProcessSubstitution(token.kind)) return CommandFragmentKind.shell;
    if (!opensExpressionCommandFragment(token, source)) return CommandFragmentKind.none;
    if (token.kind == TokenKind.dollar && token.offset + 2 < source.length && source[token.offset + 2] == '(')
        return CommandFragmentKind.arithmetic;
    if ((lexer.expressionMode || lexer.previewsExpressionCapture) && atomExpected)
        return CommandFragmentKind.expression;
    if (token.kind == TokenKind.dollar || (token.kind == TokenKind.at && spliceSyntax.enabled))
        return CommandFragmentKind.shell;
    return CommandFragmentKind.none;
}

package bool expressionExpectsAtomAfter(TokenKind kind) {
    switch (kind) {
    case TokenKind.name: case TokenKind.integer: case TokenKind.floating:
    case TokenKind.stringValue: case TokenKind.doubleQuoted: case TokenKind.charValue:
    case TokenKind.backtickSubstitution:
    case TokenKind.trueKeyword: case TokenKind.falseKeyword: case TokenKind.nullKeyword:
    case TokenKind.rightParen: case TokenKind.rightBracket: case TokenKind.rightBrace:
        return false;
    default:
        return true;
    }
}

/// Operator discovery treats a parsed case as one compound command. Its
/// pattern parentheses, pipes and bracket expressions are not shell grouping
/// or pipeline operators. Reuse the structural parser rather than balancing
/// case syntax with a second, approximate grammar.
private struct SyntaxCursor {
    size_t offset;
    bool afterNewline;
    bool atEnd;

    size_t nextLine(string source) const {
        if (afterNewline) return offset;
        auto newline = source[offset .. $].indexOf('\n');
        return newline < 0 ? source.length : offset + newline + 1;
    }
}

private struct CaptureKey {
    size_t start;
    SpliceSyntax syntax;
    HereDocumentPolicy policy;
}

private struct CaptureBoundary {
    size_t close;
    size_t requiredEnd;
    size_t scannedEnd;
}

private struct SyntaxSourceCopy {
    string copy;
    string original;
    size_t originalOffset;
    SourceGap[] gaps;
}

// One syntax pass owns these reads. Offsets belong to the original source,
// including when the validator enters a shorter slice of a capture.
package final class CaptureBoundaries {
    package CommandSpans edits;
    private string source;
    private ShellOptions options;
    private CaptureBoundary[CaptureKey] reads;
    private SyntaxSourceCopy[] syntaxCopies;

    this(string source, ShellOptions options) {
        this.source = source;
        this.options = options;
    }

    private void registerSyntaxCopy(string copy, string original, size_t originalOffset, SourceGap[] gaps = null) {
        if (copy.length && (copy.ptr != original.ptr + originalOffset || gaps.length))
            syntaxCopies ~= SyntaxSourceCopy(copy, original, originalOffset, gaps);
    }

    /// Translate a retained token from a copied parser fragment to its
    /// physical byte offset. Unmapped synthetic input carries no such proof.
    private bool syntaxOffset(string fragment, size_t offset, out size_t original) const {
        auto address = fragment.ptr + offset;
        if (address >= source.ptr && address < source.ptr + source.length) {
            original = cast(size_t)(address - source.ptr);
            return true;
        }
        foreach_reverse (entry; syntaxCopies) {
            if (address < entry.copy.ptr || address >= entry.copy.ptr + entry.copy.length) continue;
            const local = cast(size_t)(address - entry.copy.ptr);
            size_t parent = entry.originalOffset + local;
            foreach (gap; entry.gaps) {
                if (gap.offset >= local) break;
                parent += gap.removed;
            }
            return syntaxOffset(entry.original, parent, original);
        }
        return false;
    }
}

private class CommandScanner {
    private string source;
    private Lexer lexer;
    private ReturnMode returnMode;
    private bool commandStart = true;
    private bool atomExpected = true;
    private bool bracketCommand;
    private TokenKind continuation;
    private ShellOptions options;
    private bool multiline;
    private bool suppressInitialTimeKeyword;
    private SpliceSyntax spliceSyntax;
    private SyntaxCursor* syntaxCursor;
    private size_t sourceOffset;
    private HereDocumentPreview documentPreview;
    private HereDocumentPolicy hereDocumentPolicy;
    private bool readHereDocumentsAtNewline;
    private CaptureBoundaries captures;
    private size_t captureReadEnd;
    private bool retainStatementTokens;
    private Token[] statementTokens;
    private size_t statementPosition;
    private HistoryWordTrail completionTrail;
    private size_t completionSourceOffset;
    this(string source, ReturnMode returnMode, ShellOptions options = null, bool multiline = false,
            bool suppressInitialTimeKeyword = false, size_t priorDocumentEnd = 0,
            const SpliceSyntax* spliceSyntax = null, SyntaxCursor* syntaxCursor = null, size_t sourceOffset = 0,
            HereDocumentPreview documentPreview = null,
            HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow,
            bool readHereDocumentsAtNewline = false, CaptureBoundaries captures = null) {
        this.source = source;
        this.returnMode = returnMode;
        this.options = options;
        this.multiline = multiline;
        this.suppressInitialTimeKeyword = suppressInitialTimeKeyword;
        this.syntaxCursor = syntaxCursor;
        this.sourceOffset = sourceOffset;
        this.documentPreview = documentPreview;
        this.hereDocumentPolicy = hereDocumentPolicy;
        this.readHereDocumentsAtNewline = readHereDocumentsAtNewline;
        this.captures = captures;
        this.spliceSyntax = spliceSyntax !is null ? *spliceSyntax : options is null ? SpliceSyntax.init : options.spliceSyntax();
        resetLexer(0, [], priorDocumentEnd);
    }

    private void resetLexer(size_t offset, HereDocument[] documents = [], size_t priorDocumentEnd = 0) {
        if (lexer !is null && offset < lexer.priorDocumentEnd)
            priorDocumentEnd = lexer.priorDocumentEnd;
        lexer = new Lexer(source, true, offset, true, options, documents, priorDocumentEnd,
            true, ParameterWordMode.none, documentPreview, hereDocumentPolicy);
        lexer.multiline = multiline;
        lexer.readHereDocumentsAtNewline = readHereDocumentsAtNewline;
        lexer.captureBoundaries = captures;
    }
    void rewindStatement() {
        retainStatementTokens = true;
        statementPosition = 0;
    }

    HereDocument[size_t] documents() {
        // The statement probes use bodies at the shared terminator, or
        // during the first read when the background operator ends a command.
        assert(!retainStatementTokens || statementPosition == statementTokens.length);
        return lexer.hereDocuments;
    }

    Token next() {
        if (!retainStatementTokens) return readNext();
        if (statementPosition == statementTokens.length) statementTokens ~= readNext();
        return statementTokens[statementPosition++];
    }

    private Token readNext() {
        Token token;
        bool readToken;
        ProgramParser lookahead;
        scope (exit) {
            if (syntaxCursor !is null) {
                const newline = lexer.newlineErrorOffset || (readToken && token.kind == TokenKind.newline);
                auto localOffset = lexer.newlineErrorOffset ? lexer.newlineErrorOffset :
                    newline ? token.offset + 1 : lexer.offset;
                const consumed = sourceOffset + localOffset;
                const atEnd = !newline && lexer.offset == source.length && (!readToken || token.kind == TokenKind.eof);
                if (consumed > syntaxCursor.offset || (consumed == syntaxCursor.offset && (atEnd || !syntaxCursor.atEnd)))
                    *syntaxCursor = SyntaxCursor(consumed, newline, atEnd);
            }
        }
        scope (failure) {
            if (syntaxCursor !is null && lookahead !is null) {
                auto failure = lookahead.syntaxFailure();
                *syntaxCursor = SyntaxCursor(sourceOffset + token.offset + failure.nextLine(lookahead.source_),
                    true, failure.atEnd);
            }
        }
        ProgramParser startLookahead(bool wordsOnly = false) {
            const track = syntaxCursor !is null;
            lookahead = new ProgramParser(source[token.offset .. $], true, returnMode, wordsOnly,
                options, null, false, multiline, &spliceSyntax, true, ParameterWordMode.none, track,
                documentPreview, hereDocumentPolicy);
            if (completionTrail !is null) {
                lookahead.historyTrail_ = completionTrail;
                lookahead.historySourceOffset_ = completionSourceOffset + token.offset;
            }
            if (track) lookahead.advance();
            return lookahead;
        }
        do { token = nextCommandToken(lexer, spliceSyntax, source); }
        while (continuation != TokenKind.eof && token.kind == TokenKind.newline);
        readToken = true;
        if (continuation == TokenKind.pipeAmp && !token.wordBracket) {
            string message;
            switch (token.kind) {
            case TokenKind.eof: message = "Unexpected EOF while parsing command"; break;
            case TokenKind.semicolon: case TokenKind.amp: case TokenKind.pipe: case TokenKind.pipeAmp:
            case TokenKind.andIf: case TokenKind.orIf: case TokenKind.rightParen: case TokenKind.rightBrace:
                message = "Invalid word while parsing command";
                break;
            default: break;
            }
            if (message.length) {
                auto error = new ParseError(message);
                error.locate(source, token.offset);
                throw error;
            }
        }
        auto fragment = commandFragmentKind(lexer, token, source, spliceSyntax, atomExpected);
        if (captures !is null && fragment != CommandFragmentKind.shell) {
            // These tokens use the forward lexer. Other paths can hand an
            // unbounded suffix to a second parser or reinterpret a token.
            switch (token.kind) {
            case TokenKind.name: case TokenKind.stringValue: case TokenKind.doubleQuoted:
            case TokenKind.minus: case TokenKind.shiftLeft: case TokenKind.semicolon:
            case TokenKind.newline: case TokenKind.rightParen:
                break;
            default: captureReadEnd = source.length; break;
            }
        }
        atomExpected = expressionExpectsAtomAfter(token.kind);
        auto suppressTime = suppressInitialTimeKeyword;
        suppressInitialTimeKeyword = false;
        continuation = isPipelineOperator(token.kind) || token.kind == TokenKind.andIf || token.kind == TokenKind.orIf
            ? token.kind : TokenKind.eof;
        if (commandStart) bracketCommand = token.kind == TokenKind.name && token.text == "test" ||
            token.kind == TokenKind.leftBracket && !(token.offset + 1 < source.length && source[token.offset + 1] == '[');
        // In test/[ argv, square brackets are ordinary word bytes rather
        // than command-language grouping. Runtime arity checks own the ].
        if (token.wordBracket || (bracketCommand && (token.kind == TokenKind.leftBracket || token.kind == TokenKind.rightBracket))) {
            commandStart = false;
            return Token(TokenKind.name, token.text, token.offset);
        }
        if (fragment == CommandFragmentKind.arithmetic) {
            if (options !is null && options.get("no_parse_sh_arith"))
                throw new ParseError("Shell arithmetic substitutions are disabled (no_parse_sh_arith)");
            auto end = shellArithmeticEnd(source, token.offset + 1);
            parseShellArithmetic(source[token.offset + 3 .. end - 2], options);
            // Arithmetic is part of the current command word, with the
            // surrounding lexer's pending here-documents still in scope.
            lexer.skipScalarExpansion(end);
            commandStart = false;
            atomExpected = false;
            return Token(TokenKind.name, source[token.offset .. end], token.offset);
        }
        // The nested command needs a shell lexer, even when this scanner is
        // currently looking through a variable declaration or other expression.
        if (fragment == CommandFragmentKind.shell || fragment == CommandFragmentKind.expression) {
            auto policy = fragment == CommandFragmentKind.expression ? HereDocumentPolicy.disallow : hereDocumentPolicy;
            size_t required;
            auto end = commandFragmentClose(source, token.offset + 2, options,
                &spliceSyntax, syntaxCursor, documentPreview, sourceOffset, policy, captures, &required) + 1;
            if (required > captureReadEnd) captureReadEnd = required;
            lexer.skipScalarExpansion(end);
            commandStart = false;
            atomExpected = false;
            return Token(TokenKind.name, source[token.offset .. end], token.offset);
        }
        // Shell arithmetic is one command. Its operators must not be exposed
        // to the enclosing pipeline/and-or scanner.
        if (commandStart && token.kind == TokenKind.leftParen &&
                token.offset + 1 < source.length && source[token.offset + 1] == '(') {
            auto parser = startLookahead();
            parser.parseSubshell(null);
            auto end = token.offset + parser.current_.offset;
            resetLexer(end);
            commandStart = false;
            return Token(TokenKind.name, source[token.offset .. end], token.offset);
        }
        auto timingEnd = commandStart && !suppressTime ? timeKeywordEnd(source, token) : 0;
        if (commandStart && token.text == "time") captureReadEnd = source.length;
        if (timingEnd) {
            // A marker keeps timed pipeline ownership visible to splitters
            // without recursively validating the same timed subtree.
            while (lexer.peek(&spliceSyntax).offset < timingEnd) lexer.next(&spliceSyntax);
            token.timingPrefix = true;
            commandStart = true;
            return token;
        }
        if (commandStart && token.kind == TokenKind.name) {
            auto parser = startLookahead();
            ShellFunctionDefinition definition;
            bool functionLookahead;
            if (parser.scanShellFunction(definition, &functionLookahead)) {
                captureReadEnd = source.length;
                auto end = token.offset + definition.endOffset;
                resetLexer(end, shiftedDocuments(definition.pendingDocuments, token.offset));
                commandStart = false;
                return Token(TokenKind.name, source[token.offset .. end], token.offset);
            }
            if (functionLookahead) captureReadEnd = source.length;
            // A literal brace attached to a command-name token belongs to
            // that word. Do not probe parameter or expression substitutions
            // as fragments: they keep their own structural boundaries.
            auto tokenEnd = token.offset + token.text.length;
            bool literalCommandStart = token.offset == 0 ||
                " \t\r\n;|&".indexOf(source[token.offset - 1]) >= 0;
            if (literalCommandStart && tokenEnd < source.length && (source[tokenEnd] == '{' || source[tokenEnd] == '}')) {
                captureReadEnd = source.length;
                auto wordParser = startLookahead(true);
                wordParser.readScalarWord(null, false, false, true);
                auto wordEnd = token.offset + wordParser.current_.offset;
                while (lexer.peek(&spliceSyntax).offset < wordEnd) lexer.next(&spliceSyntax);
                commandStart = false;
                return Token(TokenKind.name, source[token.offset .. wordEnd], token.offset);
            }
        }
        if (commandStart && (token.kind == TokenKind.forKeyword || token.kind == TokenKind.whileKeyword ||
                (token.kind == TokenKind.name && token.text == "until" && completeCommandWord(source, token)))) {
            captureReadEnd = source.length;
            auto parser = startLookahead();
            if (token.kind == TokenKind.forKeyword) parser.parseForCommand();
            else parser.parseWhileCommand();
            auto end = token.offset + parser.lastCompoundEnd_;
            resetLexer(end);
            commandStart = false;
            return Token(TokenKind.name, source[token.offset .. end], token.offset);
        }
        if (commandStart && token.kind == TokenKind.ifKeyword) {
            auto parser = startLookahead();
            parser.parseIfCommand();
            auto end = token.offset + parser.lastCompoundEnd_;
            resetLexer(end);
            commandStart = false;
            return Token(TokenKind.name, source[token.offset .. end], token.offset);
        }
        if (commandStart && (atGreaseConditionalBracket(source, token, "⟦") ||
                (token.kind == TokenKind.leftBracket && lexer.peek(&spliceSyntax).kind == TokenKind.leftBracket &&
                    lexer.peek(&spliceSyntax).offset == token.offset + 1))) {
            auto parser = startLookahead();
            parser.parseDoubleBracket(null);
            auto end = token.offset + parser.lastCompoundEnd_;
            lexer = lexer.restartAtConditionalBoundary(end);
            commandStart = false;
            return Token(TokenKind.name, source[token.offset .. end], token.offset);
        }
        if (commandStart && token.kind == TokenKind.caseKeyword) {
            auto parser = startLookahead();
            // Operator discovery only needs the end of the command. Checking
            // each arm here and again in parseStatement doubles the number
            // of body parses at every nested case.
            parser.parseCase(null, false, syntaxCursor !is null);
            auto end = token.offset + parser.current_.offset;
            resetLexer(end);
            commandStart = false;
            return Token(TokenKind.caseKeyword, source[token.offset .. end], token.offset);
        }
        // Operator discovery runs before the typed argument parser. Preview
        // its top-level delimiters so a rejected header can end this line.
        if (!commandStart && (token.kind == TokenKind.leftParen || token.kind == TokenKind.leftBracket) &&
                token.offset && (source[token.offset - 1] == ' ' || source[token.offset - 1] == '\t'))
            lexer.previewExpressionDelimiter(true);
        commandStart = token.kind == TokenKind.newline || token.kind == TokenKind.semicolon ||
            token.kind == TokenKind.leftBrace || isPipelineOperator(token.kind) ||
            token.kind == TokenKind.andIf || token.kind == TokenKind.orIf ||
            (!bracketCommand && token.kind == TokenKind.bang);
        return token;
    }
}

/// Find the end of an embedded command with the command
/// scanner. The caller still owns validation of the completed fragment.
package size_t commandFragmentClose(string source, size_t start, ShellOptions options,
        const SpliceSyntax* spliceSyntax, SyntaxCursor* cursor = null,
        HereDocumentPreview documents = null, size_t sourceOffset = 0,
        HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.disallow,
        CaptureBoundaries captures = null, size_t* requiredEnd = null, bool quoteCursor = false) {
    if (hereDocumentPolicy == HereDocumentPolicy.allow) hereDocumentPolicy = HereDocumentPolicy.allowAtCaptureEnd;
    if ((!quoteCursor && cursor !is null) || documents !is null || (captures !is null && (options !is captures.options ||
            source.ptr < captures.source.ptr || source.ptr + source.length > captures.source.ptr + captures.source.length)))
        captures = null;
    size_t base;
    CaptureKey key;
    if (captures !is null) {
        base = cast(size_t)(source.ptr - captures.source.ptr);
        const syntax = spliceSyntax !is null ? *spliceSyntax : options is null ? SpliceSyntax.init : options.spliceSyntax();
        key = CaptureKey(base + start, syntax, hereDocumentPolicy);
        auto previous = key in captures.reads;
        const end = base + source.length;
        if (previous !is null && previous.requiredEnd <= end && end <= previous.scannedEnd) {
            if (requiredEnd !is null) *requiredEnd = previous.requiredEnd - base;
            return previous.close - base;
        }
    }
    auto scanner = new CommandScanner(source[start .. $], ReturnMode.shell, options,
        false, false, 0, spliceSyntax, cursor, sourceOffset + start, documents, hereDocumentPolicy,
        hereDocumentPolicy == HereDocumentPolicy.allowAtCaptureEnd, captures);
    int depth;
    while (true) {
        auto token = scanner.next();
        if (token.kind == TokenKind.rightParen && !depth) {
            const close = start + token.offset;
            size_t required = source.length;
            if (captures !is null) {
                // The forward lexer has at most three bytes of fixed token
                // lookahead. Variable-length lookahead reports its own end.
                import std.algorithm : max, min;
                required = max(min(close + 4, source.length),
                    start + max(scanner.captureReadEnd, scanner.lexer.captureReadEnd));
                captures.reads[key] = CaptureBoundary(base + close, base + required, base + source.length);
            }
            if (requiredEnd !is null) *requiredEnd = required;
            return close;
        }
        if (token.kind == TokenKind.eof) throw new ParseError("Unterminated command fragment");
        ProgramParser.adjustDepth(depth, token);
    }
}

package size_t scanQuotedCommand(string source, size_t start, ShellOptions options,
        HereDocumentPolicy hereDocumentPolicy, HereDocumentPreview documents, ref size_t newlineErrorOffset,
        CaptureBoundaries captures = null, size_t* requiredEnd = null) {
    SyntaxCursor cursor;
    // A successful quoted scan never reads this cursor. On errors the lexer
    // needs it to report the newline that requested a disallowed document.
    try return commandFragmentClose(source, start, options, null, &cursor, documents, 0,
        hereDocumentPolicy, captures, requiredEnd, true);
    catch (YshError error) {
        if (error.msg == missingHereDocument) throw error;
        if (error.msg != expressionHereDocument) return size_t.max;
        if (cursor.afterNewline) newlineErrorOffset = cursor.offset;
        throw error;
    }
}

// Simple operands can be scanned without constructing a word lexer. Hand
// off as soon as a quote, escape, subscript, or parenthesized part can hide
// a brace from this scan.
private size_t plainParameterClose(string source, size_t position) {
    int depth = 1;
    bool slash;
    for (; position < source.length; ++position) {
        switch (source[position]) {
        case '/': slash = true; break;
        case '{':
            if (slash) return size_t.max;  // substitution replacement or nested parameter
            ++depth;
            break;
        case '}':
            if (--depth == 0) return position;
            break;
        case '(': case '[': case '"': case '\'': case '`': case '\\':
            return size_t.max;
        default: break;
        }
    }
    return size_t.max;
}

private bool parameterTransformOperator(char operation) {
    return "#%/,^".indexOf(operation) >= 0;
}

// A # or ! before another parameter starts a length or indirection.
// Before a suffix it names the argument count or last background PID.
package bool hasParameterPrefix(string parameter) {
    return parameter.length > 1 && (parameter[0] == '#' || parameter[0] == '!') &&
        (ProgramParser.asciiIdentifierContinue(parameter[1]) || "@*?-$!#".indexOf(parameter[1]) >= 0);
}

// Braced parameters have their own word grammar. A command inside an
// operand owns every byte up to its closing parenthesis.
package size_t parameterExpansionClose(string source, size_t openOffset, bool quoted,
        ShellOptions options, const SpliceSyntax* spliceSyntax, HereDocumentPolicy policy,
        HereDocumentPreview preview, CaptureBoundaries captures = null,
        size_t* newlineErrorOffset = null) {
    auto operand = openOffset + 1;
    const plainClose = plainParameterClose(source, operand);
    if (plainClose != size_t.max) return plainClose;
    if (hasParameterPrefix(source[operand .. $])) ++operand;
    if (operand < source.length && ProgramParser.asciiIdentifierContinue(source[operand])) {
        do { ++operand; }
        while (operand < source.length && ProgramParser.asciiIdentifierContinue(source[operand]));
    } else if (operand < source.length && "@*?-$!#".indexOf(source[operand]) >= 0) ++operand;
    if (operand < source.length && source[operand] == '[')
        operand = ProgramParser.substitutionClose(source, operand, '[', ']') + 1;
    auto test = ProgramParser.parameterTest(source[operand .. $]);
    const transform = operand < source.length && parameterTransformOperator(source[operand]);
    const substitution = transform && source[operand] == '/';
    if (!test.operation && !transform)
        return ProgramParser.substitutionClose(source, openOffset, '{', '}');
    if (transform) ++operand;
    else operand += test.colon ? 2 : 1;

    size_t commandEnd(size_t commandStart) {
        SyntaxCursor cursor;
        try return commandFragmentClose(source, commandStart, options, spliceSyntax,
            newlineErrorOffset is null ? null : &cursor, preview, 0, policy, captures, null, true) + 1;
        catch (ExpressionHereDocumentError error) {
            if (newlineErrorOffset !is null && cursor.afterNewline) *newlineErrorOffset = cursor.offset;
            throw error;
        }
    }

    int depth = 1;
    if (!quoted || transform) {
        auto lexer = new Lexer(source, true, operand, false, options, [], 0, true,
            ParameterWordMode.argument, preview, policy);
        lexer.captureBoundaries = captures;
        const syntax = spliceSyntax !is null ? *spliceSyntax : options is null ? SpliceSyntax.init : options.spliceSyntax();
        for (;;) {
            bool inArm = lexer.inExtendedGlobArm;
            Token token;
            try token = nextCommandToken(lexer, syntax, source);
            catch (ExpressionHereDocumentError error) {
                if (newlineErrorOffset !is null && lexer.newlineErrorOffset)
                    *newlineErrorOffset = lexer.newlineErrorOffset;
                throw error;
            }
            if (token.kind == TokenKind.eof) break;
            if (isProcessSubstitution(token.kind)) {
                lexer.skipScalarExpansion(commandEnd(token.offset + 2));
            } else if (token.kind == TokenKind.dollar && lexer.offset == token.offset + 1 &&
                    source[lexer.offset .. $].startsWith("(")) {
                const open = lexer.offset;
                lexer.skipScalarExpansion(source[open .. $].startsWith("((")
                    ? shellArithmeticEnd(source, open) : commandEnd(open + 1));
            } else if (token.kind == TokenKind.dollar && lexer.offset == token.offset + 1 &&
                    source[lexer.offset .. $].startsWith("[")) {
                lexer.skipScalarExpansion(ProgramParser.substitutionClose(source, lexer.offset, '[', ']') + 1);
            } else if (token.kind == TokenKind.name && !inArm) {
                foreach (i, ch; token.text) {
                    // A bare { in a substitution is literal. The first
                    // unquoted } closes it. Nested ${...} is a separate token.
                    if (ch == '{' && !substitution) ++depth;
                    else if (ch == '}' && --depth == 0) return token.offset + i;
                }
            }
        }
    } else {
        // A double-quoted test operand has no process substitution of its
        // own, but a nested parameter can switch to an unquoted pattern.
        for (auto position = operand; position < source.length;) {
            auto ch = source[position];
            if (ch == '\\') { position += 2; continue; }
            if (ch == '`') {
                readBacktickCommand(source, position, true);
                continue;
            }
            if (ch == '$' && position + 1 < source.length) {
                switch (source[position + 1]) {
                case '{':
                    position = parameterExpansionClose(source, position + 1, true, options,
                        spliceSyntax, policy, preview, captures, newlineErrorOffset) + 1;
                    continue;
                case '(':
                    position = source[position + 1 .. $].startsWith("((")
                        ? shellArithmeticEnd(source, position + 1) : commandEnd(position + 2);
                    continue;
                case '[':
                    position = ProgramParser.substitutionClose(source, position + 1, '[', ']') + 1;
                    continue;
                default: break;
                }
            }
            if (ch == '"' || source[position .. $].startsWith("$'")) {
                auto lexer = new Lexer(source, true, position, false, options, [], 0, true,
                    ParameterWordMode.argument, preview, policy);
                lexer.captureBoundaries = captures;
                try lexer.next(spliceSyntax);
                catch (ExpressionHereDocumentError error) {
                    if (newlineErrorOffset !is null && lexer.newlineErrorOffset)
                        *newlineErrorOffset = lexer.newlineErrorOffset;
                    throw error;
                }
                position = lexer.offset;
                continue;
            }
            if (ch == '{') ++depth;
            else if (ch == '}' && --depth == 0) return position;
            ++position;
        }
    }
    throw new LexError("Unterminated braced parameter");
}

unittest {
    import std.exception : assertThrown;
    auto source = "cat <<D)'a'";
    auto captures = new CaptureBoundaries(source, null);
    size_t close(string view) {
        return commandFragmentClose(view, 0, null, null, null, null, 0,
            HereDocumentPolicy.allow, captures);
    }
    // The here-document delimiter reader inspects bytes after the closer.
    assert(close(source) == 7);
    assertThrown!LexError(close(source[0 .. $ - 1]));
    assert(close(source[0 .. 8]) == 7);
    assert(close(source) == 7);

    source = "write -- leaf\n)\nfollowing text";
    captures = new CaptureBoundaries(source, null);
    assert(close(source) == 14);
    const key = CaptureKey(0, SpliceSyntax.init, HereDocumentPolicy.allowAtCaptureEnd);
    const required = captures.reads[key].requiredEnd;
    assert(required < source.length && close(source[0 .. required]) == 14);
    assert(captures.reads[key].scannedEnd == source.length);
}

// An incomplete parameter word may already contain a complete command
// header. Use its ordinary syntax-only parser to recognize the redirect.
package void previewIncompleteParameter(string parameter, bool quoted, ShellOptions options,
        const SpliceSyntax* spliceSyntax, HereDocumentPreview documents) {
    auto parser = new ProgramParser("", true, ReturnMode.shell, true, options, null, false, false,
        spliceSyntax, true, ParameterWordMode.none, false, documents, HereDocumentPolicy.disallow);
    try parser.evaluateBracedParameter(parameter, null, quoted);
    catch (ExpressionHereDocumentError error) { throw error; }
    catch (YshError) {} // Leave other incomplete syntax to the caller.
}

class ShellExit : Exception {
    int status;

    this(int status) {
        super("YSH exit");
        this.status = status;
    }
}

class ShellInterrupt : ShellExit {
    this() { super(130); }
}

/// Automatic failure propagation is catchable by try. An explicit exit still
/// terminates the shell even inside try, as in the reference error model.
class Errexit : ShellExit {
    string diagnostic;
    SourcePosition location;

    this(int status, string diagnostic = "", SourcePosition location = SourcePosition.init) {
        super(status);
        this.diagnostic = diagnostic;
        this.location = location;
    }

    void report(Memory mem) const {
        if (!mem.options.get("verbose_errexit")) return;
        import core.sys.posix.unistd : getpid;
        auto message = diagnostic.length ? diagnostic : format("Command failed with status %s", status);
        mem.diagnostic(formatSourceDiagnostic(location, format("errexit PID %s: %s", getpid(), message)));
    }
}

package class LoopControl : Exception {
    bool shouldBreak;
    size_t levels;
    SourcePosition location;

    this(bool shouldBreak, size_t levels, SourcePosition location) {
        super(shouldBreak ? "YSH break" : "YSH continue");
        this.shouldBreak = shouldBreak;
        this.levels = levels;
        this.location = location;
    }

    void reportProcessBoundary(Memory mem) const {
        mem.diagnostic(formatSourceDiagnostic(location, "Loop and control flow can't be in different processes"));
    }
}

private class BraceRedirectError : Exception {
    this() { super("Brace expansion not allowed (try adding quotes)"); }
}

private struct HistoryWordSpan {
    size_t start, end;
}

private final class HistoryWordTrail {
    HistoryWordSpan[] words;
    bool completing;
    HistoryWordSpan redirectPath;
}

// The parser is reconstructed on each call. Its syntax checks often look
// for absent ASCII punctuation. Phobos indexOf can skip whole blocks with
// memchr, while lastIndexOf walks each byte. Keep one scalar tail at most.
private ptrdiff_t lastSyntaxByte(string source, char punctuation) {
    enum block = 512;
    while (source.length > block) {
        const start = source.length - block;
        auto tail = source[start .. $];
        if (tail.indexOf(punctuation) >= 0)
            return cast(ptrdiff_t)start + tail.lastIndexOf(punctuation);
        source = source[0 .. start];
    }
    return source.lastIndexOf(punctuation);
}

unittest {
    import std.array : replicate;
    auto bytes = "\xff\0x".replicate(700).dup;
    foreach (i; [0, 1, 511, 512, 513, 1023, 1024, 1025, 1587, 1588, 2099]) {
        bytes[i] = '@';
        foreach (end; [i, i + 1, bytes.length]) {
            auto src = bytes[0 .. end].idup;
            assert(lastSyntaxByte(src, '@') == src.lastIndexOf('@'));
            assert(lastSyntaxByte(src, ';') == -1);
        }
    }
}

/// First command-language parser layer for the D translation.
///
/// Oils already has a split between command parsing and YSH expression
/// parsing. This parser recognizes translated declaration, mutation,
/// function, return, conditional, and while-loop command forms, while
/// expression text is handed to the expression parser. Unsupported command
/// forms fail closed.
class ProgramParser {
    private size_t parsedCommands_;
    private bool parsedSimple_;
    private size_t simpleOffset_;

    // trap -p prints source only for command.Simple in the reference. Other
    // command variants retain its explicit '<unknown>' display marker.
    string commandSourceCode() {
        if (parsedCommands_ != 1 || !parsedSimple_) return "<unknown>";
        auto begin = simpleOffset_;
        while (begin && source_[begin - 1] != '\n') --begin;
        auto end = simpleOffset_;
        while (end < source_.length && source_[end] != '\n') ++end;
        if (end < source_.length) ++end;
        return source_[begin .. end];
    }
    private bool allowProcessReplacement_;
    private bool redirectStatusChecked_;
    private string source_;
    private Lexer lexer_;
    private Token current_;
    private Memory activeMemory_;
    private string[string] visibleAliases_;
    private bool syntaxOnly_;
    private ReturnMode returnMode_;
    private bool executedCommand_;
    private DescriptorScope redirectionOwner_;
    private bool suppressInitialTimeKeyword_;
    private ShellOptions parserOptions_;
    private SpliceSyntax spliceSyntax_;
    private bool fixedSpliceSyntax_;
    private bool spliceSearchInitialized_;
    private ptrdiff_t lastAtOffset_;
    private size_t checkedSyntaxEnd_;
    private ptrdiff_t lastQuoteOffset_ = -2;
    private ptrdiff_t lastDollarOffset_ = -2;
    private ptrdiff_t lastBraceRangeStart_ = -2;
    private ptrdiff_t lastSiblingSeparatorOffset_ = -2;
    private bool validateAllLogicalLines_;
    private bool trackSyntaxCursor_;
    private HereDocumentPreview documentPreview_;
    private HereDocumentPolicy hereDocumentPolicy_;
    private CaptureBoundaries captureBoundaries_;
    private CommandSpans edits_;
    private bool readingToken_;
    private SyntaxCursor scannedSyntax_;
    private size_t nestedSyntaxRestart_ = size_t.max;
    private bool lastWordTriple_;
    private bool lastWordStatic_;
    private bool retainSyntaxTree_;
    private bool groupSyntaxLines_;
    private bool inCommandList_;
    private size_t firstUnsupportedSyntax_ = size_t.max;
    private SyntaxNode[] syntaxCommands_;
    private SourceTokenTape sourceTokenTape_;
    private HistoryWordTrail historyTrail_;
    private SourceRewrite sourceRewrite_;
    private size_t historySourceOffset_;
    private bool attributeScope_;
    private bool multiline_;
    private size_t lastBlockEnd_;
    private size_t lastCompoundEnd_;
    private VariableChecker variableChecker_;

    this(string source, bool syntaxOnly = false, ReturnMode returnMode = ReturnMode.shell, bool wordsOnly = false,
            ShellOptions options = null, VariableChecker variableChecker = null, bool attributeScope = false,
            bool multiline = false, const SpliceSyntax* spliceSyntax = null, bool extendedGlobEnabled = true,
            ParameterWordMode parameterWordMode = ParameterWordMode.none, bool deferFirstToken = false,
            HereDocumentPreview documentPreview = null,
            HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow,
            CaptureBoundaries captureBoundaries = null) {
        source_ = source;
        returnMode_ = returnMode;
        syntaxOnly_ = syntaxOnly;
        trackSyntaxCursor_ = deferFirstToken;
        documentPreview_ = documentPreview;
        hereDocumentPolicy_ = hereDocumentPolicy;
        captureBoundaries_ = captureBoundaries;
        attributeScope_ = attributeScope;
        multiline_ = multiline;
        parserOptions_ = options;
        fixedSpliceSyntax_ = spliceSyntax !is null;
        spliceSyntax_ = fixedSpliceSyntax_ ? *spliceSyntax : options is null ? SpliceSyntax.init : options.spliceSyntax();
        variableChecker_ = variableChecker is null ? new VariableChecker() : variableChecker;
        lexer_ = new Lexer(source, true, 0, !wordsOnly, options, [], 0, extendedGlobEnabled, parameterWordMode,
            documentPreview_, hereDocumentPolicy_);
        lexer_.multiline = multiline_;
        lexer_.captureBoundaries = captureBoundaries_;
        if (!deferFirstToken) advance();
    }

    /// Syntax checking shares the structural and word parsers with execution,
    /// but has no Memory, streams, variable lookup or evaluator invocation.
    /// Builtin arguments are words: their runtime arity/option checks do not
    /// run under -n. Bodies and substitutions are checked unconditionally.
    void parse() {
        assert(syntaxOnly_);
        size_t lineStart;
        skipEndStatements(false, true);
        while (current_.kind != TokenKind.eof) {
            const start = current_.offset;
            const commandCount = syntaxCommands_.length;
            parseStatement();
            if (edits_ !is null) edits_.statement(source_, start, current_.offset);
            if (retainSyntaxTree_) {
                assert(syntaxCommands_.length <= commandCount + 1);
                if (syntaxCommands_.length == commandCount) syntaxCommands_ ~= cast(SyntaxNode)null;
                if (firstUnsupportedSyntax_ == size_t.max && syntaxCommands_[$ - 1] is null)
                    firstUnsupportedSyntax_ = start;
                if (current_.kind == TokenKind.semicolon) {
                    syntaxCommands_[$ - 1] = syntaxSentence(syntaxCommands_[$ - 1], "Op_Semi", current_.text);
                    advance();
                    if (current_.kind == TokenKind.semicolon) throw new ParseError("Expected command after ';'");
                }
                if (groupSyntaxLines_ && isEndStatement(current_.kind)) {
                    auto line = syntaxCommandList(syntaxCommands_[lineStart .. $]);
                    syntaxCommands_ = syntaxCommands_[0 .. lineStart];
                    syntaxCommands_ ~= line;
                    lineStart = syntaxCommands_.length;
                }
            }
            skipEndStatements();
        }
    }

    /// Validate the same fragment used for execution, collecting the parsed
    /// children only for the syntax-tree tool.
    private SyntaxNode[] parseSyntaxFragment(string source, bool multiline = false,
            VariableChecker variableChecker = null) {
        SyntaxNode[] children;
        .parseProgram(source, returnMode_, parserOptions_, variableChecker, attributeScope_, multiline_ || multiline, false,
            &spliceSyntax_, documentPreview_, hereDocumentPolicy_, captureBoundaries_, &children);
        return children;
    }

    /// Build a tree for a word substitution that the word parser has already
    /// validated. The capture has its own shell parser and variable scope.
    private SyntaxNode syntaxCapture(string source, bool quoted, out size_t consumed,
            TokenKind opener = TokenKind.eof) {
        if (opener == TokenKind.extendedGlobOpen) {
            auto parser = new ProgramParser(source, true, returnMode_, false, parserOptions_, null,
                attributeScope_, multiline_, &spliceSyntax_, true, ParameterWordMode.none, false,
                documentPreview_, hereDocumentPolicy_, captureBoundaries_);
            // A leading @ was already classified by the surrounding word.
            if (parser.current_.kind == TokenKind.at && parser.lexer_.canOpenLeadingAtExtendedGlob)
                parser.current_ = parser.lexer_.openLeadingAtExtendedGlob();
            if (parser.current_.kind != TokenKind.extendedGlobOpen) return null;
            ShellWord word;
            SyntaxNode syntax;
            consumed = parser.readExtendedGlob(word, null, &syntax);
            return syntax;
        }
        if (source.startsWith("${")) {
            const close = parameterExpansionClose(source, 1, quoted, parserOptions_, &spliceSyntax_,
                hereDocumentPolicy_, documentPreview_, captureBoundaries_);
            consumed = close + 1;
            return syntaxBracedParameter(source[0 .. consumed], quoted);
        }
        // A quoted parameter operand can itself contain a quoted word part.
        if (quoted && (source.startsWith("\"") || source.startsWith("$'"))) {
            auto lexer = new Lexer(source, true, 0, false, parserOptions_, [], 0, true,
                ParameterWordMode.argument, documentPreview_, hereDocumentPolicy_);
            lexer.captureBoundaries = captureBoundaries_;
            auto token = lexer.next(&spliceSyntax_);
            consumed = lexer.offset;
            if (token.kind == TokenKind.doubleQuoted && !source.startsWith("\"\"\""))
                return syntaxDoubleQuoted(token.text, &syntaxCapture);
            if (token.kind == TokenKind.stringValue && source.startsWith("$'"))
                return syntaxAnsiQuoted(token.text);
            return null;
        }
        if (source.startsWith("$((")) {
            consumed = shellArithmeticEnd(source, 1);
            return syntaxArithmeticSub(source[3 .. consumed - 2], true);
        }
        if (source.startsWith("$[") || (!quoted && source.startsWith("@["))) {
            // An unquoted substitution arrives as one complete word part.
            // Quoted input also contains the characters after the bracket.
            const close = quoted ? substitutionClose(source, 1, '[', ']') : source.length - 1;
            consumed = close + 1;
            if (source[0] == '$' && parserOptions_ !is null && !parserOptions_.get("parse_ysh_expr_sub"))
                return syntaxArithmeticSub(source[2 .. close], false);
            auto child = syntaxExpression(source[2 .. close]);
            if (child is null) return null;
            return SyntaxNode.record("ExprSub", [
                SyntaxField("left", SyntaxNode.token(source[0] == '$' ? "Left_DollarBracket" : "Lit_AtLBracket", source[0 .. 2])),
                SyntaxField("child", child),
                SyntaxField("right", SyntaxNode.token("Op_RBracket", "]")),
            ]);
        }
        if (!quoted && source.length > 1 && source[0] == '@' && asciiIdentifierStart(source[1])) {
            consumed = 2;
            while (consumed < source.length && asciiIdentifierContinue(source[consumed])) ++consumed;
            return SyntaxNode.record("word_part.Splice", [
                SyntaxField("blame_tok", SyntaxNode.token("Lit_Splice", source[0 .. consumed])),
                SyntaxField("var_name", SyntaxNode.leaf(source[1 .. consumed])),
            ]);
        }
        string openingId;
        string closingId = "Eof_RParen";
        size_t openingLength = 2;
        string command;
        const documentPolicy = hereDocumentPolicy_ == HereDocumentPolicy.disallow
            ? HereDocumentPolicy.disallow : HereDocumentPolicy.allowAtCaptureEnd;
        if (source.startsWith("`")) {
            openingId = "Left_Backtick";
            closingId = "Backtick_Right";
            openingLength = 1;
            command = readBacktickCommand(source, consumed, quoted);
        } else {
            if (source.length < 2 || source[1] != '(') return null;
            switch (source[0]) {
            case '$': openingId = "Left_DollarParen"; break;
            case '@': openingId = "Left_AtParen"; break;
            case '<': openingId = "Left_ProcSubIn"; break;
            case '>': openingId = "Left_ProcSubOut"; break;
            default: return null;
            }
            auto close = commandFragmentClose(source, openingLength, parserOptions_, &spliceSyntax_,
                null, null, 0, documentPolicy, captureBoundaries_);
            consumed = close + 1;
            command = source[openingLength .. close];
        }
        SyntaxNode[] children;
        // Backticks are reparsed after unquoting, with their own physical lines.
        auto sources = openingLength == 1 ? null : captureBoundaries_;
        .parseProgram(command, ReturnMode.shell, parserOptions_, null, false, false, false,
            &spliceSyntax_, null, documentPolicy, sources, &children);
        auto child = children.length ? syntaxCommandList(children) : SyntaxNode.group("command.NoOp", []);
        if (child is null) return null;
        return SyntaxNode.record("CommandSub", [
            SyntaxField("left_token", SyntaxNode.token(openingId, source[0 .. openingLength])),
            SyntaxField("child", child),
            SyntaxField("right", SyntaxNode.token(closingId, source[consumed - 1 .. consumed])),
        ]);
    }

    private SyntaxNode syntaxArithmeticSub(string source, bool parentheses) {
        auto child = parseShellArithmetic(source, parserOptions_).syntaxNode(&syntaxCapture);
        if (child is null) return null;
        return SyntaxNode.record("word_part.ArithSub", [
            SyntaxField("left", parentheses ? SyntaxNode.token("Left_DollarDParen", "$((")
                : SyntaxNode.token("Left_DollarBracket", "$[")),
            SyntaxField("anode", child),
            SyntaxField("right", parentheses ? SyntaxNode.token("Right_DollarDParen", ")")
                : SyntaxNode.token("Arith_RBracket", "]")),
        ]);
    }

    private SyntaxNode syntaxExpression(string source, SyntaxExpressionMode mode = SyntaxExpressionMode.testList) {
        return parseSyntaxExpression(source, parserOptions_, &spliceSyntax_, &syntaxCapture, mode, captureBoundaries_);
    }

    private SyntaxNode syntaxBracedParameter(string source, bool quoted) {
        const parameter = source[2 .. $ - 1];
        const hasPrefix = hasParameterPrefix(parameter);
        const prefix = hasPrefix ? parameter[0 .. 1] : "";
        const operand = parameter[prefix.length .. $];
        size_t end;
        auto reference = parseParameterReference(operand, end);
        auto suffix = operand[end .. $];
        const name = reference.name;
        const nameId = parameterNameId(name);
        if (parserOptions_ !is null && parserOptions_.get("no_parse_sh_arith") &&
                (reference.index !is null || suffix.startsWith(":") && !parameterTest(suffix).operation)) {
            auto offset = reference.index !is null ? cast(size_t)operand.indexOf('[') + 1 : end + 1;
            offset += 2 + prefix.length;
            while (offset < source.length && isCommandWhitespace(source[offset])) ++offset;
            auto error = new ParseError("POSIX shell arithmetic isn't allowed (no_parse_sh_arith)");
            error.locate(source, offset);
            throw error;
        }
        if (!prefix.length && !reference.subscript.length && !suffix.length)
            return syntaxBareParameter(name);

        auto fields = [
            SyntaxField("left", SyntaxNode.token("Left_DollarBrace", "${")),
            SyntaxField("name_tok", SyntaxNode.token(nameId, name)),
            SyntaxField("var_name", SyntaxNode.leaf(name)),
        ];
        if (prefix.length) fields ~= SyntaxField("prefix_op", SyntaxNode.token(parameterNameId(prefix), prefix));
        if (reference.wholeArray()) {
            fields ~= SyntaxField("bracket_op", SyntaxNode.record("bracket_op.WholeArray", [
                SyntaxField("op_id", SyntaxNode.leaf(reference.subscript == "@" ? "Lit_At" : "Arith_Star")),
            ]));
        } else if (reference.index !is null) {
            auto index = reference.index.syntaxNode(&syntaxCapture);
            if (index is null) return null;
            fields ~= SyntaxField("bracket_op", SyntaxNode.record("bracket_op.ArrayIndex", [
                SyntaxField("expr", index),
            ]));
        }

        string rightId = "Right_DollarBrace";
        if (suffix.length) {
            if (prefix == "#") return null;
            auto op = syntaxParameterSuffix(suffix, quoted, prefix == "!");
            if (op is null) return null;
            if (op.label == "suffix_op.Slice") rightId = "Arith_RBrace";
            fields ~= SyntaxField("suffix_op", op);
        }
        fields ~= SyntaxField("right", SyntaxNode.token(rightId, "}"));
        return SyntaxNode.record("BracedVarSub", fields);
    }

    // Keep the lossless token tape and the abbreviated syntax tree on the
    // same parameter grammar. Tests and static arguments inherit quote mode.
    package static string parameterOperatorId(string suffix, bool indirect, out size_t end) {
        assert(suffix.length);
        auto test = parameterTest(suffix);
        if (test.operation) {
            string op;
            switch (test.operation) {
            case '-': op = "Hyphen"; break;
            case '+': op = "Plus"; break;
            case '=': op = "Equals"; break;
            case '?': op = "QMark"; break;
            default: assert(false);
            }
            end = test.colon ? 2 : 1;
            return (test.colon ? "VTest_Colon" : "VTest_") ~ op;
        }
        end = suffix.length;
        if (parameterConversion(suffix) != ParameterConversion.none) return "VOp0_" ~ suffix[1 .. $];
        if (indirect && (suffix == "@" || suffix == "*"))
            return suffix == "@" ? "VOp3_At" : "VOp3_Star";
        end = 1;
        string patternOp;
        switch (suffix[0]) {
        case '|': return "VOpYsh_Pipe";
        case ' ': return "VOpYsh_Space";
        case ':': return "VOp2_Colon";
        case '/': return "VOp2_Slash";
        case '#': patternOp = "Pound"; break;
        case '%': patternOp = "Percent"; break;
        case '^': patternOp = "Caret"; break;
        case ',': patternOp = "Comma"; break;
        default: return null;
        }
        const doubled = suffix.length > 1 && suffix[1] == suffix[0];
        if (doubled) ++end;
        return (doubled ? "VOp1_D" : "VOp1_") ~ patternOp;
    }

    private SyntaxNode syntaxParameterSuffix(string suffix, bool quoted, bool indirect) {
        size_t end;
        auto id = parameterOperatorId(suffix, indirect, end);
        if (!id.length) return null;
        if (id.startsWith("VOpYsh_")) return SyntaxNode.record("suffix_op.Static", [
            SyntaxField("tok", SyntaxNode.token(id, suffix[0 .. end])),
            SyntaxField("arg", SyntaxNode.leaf(suffix[end .. $])),
        ]);
        if (id.startsWith("VOp0_") || id.startsWith("VOp3_")) return SyntaxNode.token(id, suffix);
        if (id == "VOp2_Colon") {
            auto slice = parseShellArithmeticSlice(suffix[1 .. $], parserOptions_);
            auto begin = slice[0].syntaxNode(&syntaxCapture);
            if (begin is null) return null;
            auto fields = [SyntaxField("begin", begin)];
            if (slice[1] !is null) {
                auto length = slice[1].syntaxNode(&syntaxCapture);
                if (length is null) return null;
                if (begin.label == "arith_expr.EmptyZero" && length.label == begin.label) {
                    // Both omitted bounds use the same ASDL nullary value.
                    begin.trackIdentity = true;
                    length = begin;
                }
                fields ~= SyntaxField("length", length);
            }
            return SyntaxNode.record("suffix_op.Slice", fields);
        }
        if (id == "VOp2_Slash") return syntaxParameterReplacement(suffix[1 .. $]);
        // Even inside double quotes, removal and case patterns are unquoted words.
        return syntaxParameterUnary(id, suffix[0 .. end], suffix[end .. $], quoted && id.startsWith("VTest_"));
    }

    private SyntaxNode syntaxParameterUnary(string id, string spelling, string source, bool quoted) {
        SyntaxNode argument;
        if (quoted) argument = syntaxQuotedParameterWord(source, &syntaxCapture);
        else {
            size_t end;
            argument = syntaxUnquotedParameterWord(source, ParameterWordMode.argument, end);
        }
        if (argument is null) return null;
        return SyntaxNode.record("suffix_op.Unary", [
            SyntaxField("op", SyntaxNode.token(id, spelling)),
            SyntaxField("arg_word", argument),
        ]);
    }

    private SyntaxNode syntaxUnquotedParameterWord(string source, ParameterWordMode mode, out size_t end) {
        BraceWordPart[] parts;
        readParameterWord(source, mode, null, true, end, TildeMode.leading, &parts);
        return parts.length ? syntaxWord(parts, &syntaxCapture, SyntaxTilde.leading, SyntaxWordMode.parameterOperand)
            : SyntaxNode.group("w", []);
    }

    private SyntaxNode syntaxParameterReplacement(string source) {
        GlobReplaceMode mode;
        const patternMode = parameterReplacementMode(source, mode);
        size_t patternEnd;
        auto pattern = syntaxUnquotedParameterWord(source, patternMode, patternEnd);
        if (pattern is null) return null;
        SyntaxNode replacement;
        if (patternEnd == source.length) replacement = SyntaxNode.group("rhs_word.Empty", []);
        else {
            size_t end;
            replacement = syntaxUnquotedParameterWord(source[patternEnd + 1 .. $], ParameterWordMode.argument, end);
        }
        if (replacement is null) return null;
        string modeId;
        final switch (mode) {
        case GlobReplaceMode.first: modeId = "Undefined_Tok"; break;
        case GlobReplaceMode.all: modeId = "Lit_Slash"; break;
        case GlobReplaceMode.prefix: modeId = "Lit_Pound"; break;
        case GlobReplaceMode.suffix: modeId = "Lit_Percent"; break;
        }
        return SyntaxNode.record("suffix_op.PatSub", [
            SyntaxField("pat", pattern),
            SyntaxField("replace", replacement),
            SyntaxField("replace_mode", SyntaxNode.leaf(modeId)),
            SyntaxField("slash_tok", SyntaxNode.token("VOp2_Slash", "/")),
        ]);
    }

    private void parseStatement() {
        checkCommandStart();
        ++parsedCommands_;
        parsedSimple_ = false;
        simpleOffset_ = current_.offset;
        CommandScanner statement;
        if (tryMultiline(null) || tryExecuteAsync(null, statement) || tryExecuteAndOr(null, statement) ||
                tryTime(null) || tryExecuteTopLevelPipeline(null, statement)) {
            return;
        }
        if (tryParseShellFunction(null) || tryExecuteTopLevelRedirect(null, null, false, &statement)) {
            return;
        }
        if (tryBareDeclaration(null)) return;
        // In a lossless parse, retain shell-word boundaries for every
        // binding in the list, including append and indexed assignments.
        if (sourceTokenTape_ is null && tryRetainedAssignment(null)) {
            if (historyTrail_ !is null) historyTrail_.words = null;
            return;
        }
        switch (current_.kind) {
        case TokenKind.leftBrace:
            auto start = current_.offset;
            auto body = collectBlock();
            if (sourceRewrite_ !is null) sourceRewrite_.replace(source_, start, start + 1, "do {");
            if (retainSyntaxTree_) {
                auto completeBody = source_[start + 1 .. lastBlockEnd_ - 1];
                syntaxCommands_ ~= parseSyntaxBraceGroup(completeBody);
            } else parseProgram(body);
            break;
        case TokenKind.leftParen: parseSubshell(null); break;
        case TokenKind.leftBracket: parseDoubleBracket(null); break;
        case TokenKind.varKeyword: parseDeclaration(null, false); break;
        case TokenKind.constKeyword: parseDeclaration(null, true); break;
        case TokenKind.setvarKeyword: parseMutation(null, AssignmentScope.local); break;
        case TokenKind.setglobalKeyword: parseMutation(null, AssignmentScope.global); break;
        case TokenKind.funcKeyword:
        case TokenKind.procKeyword:
            if (current_.kind == TokenKind.funcKeyword) parseFunction(null);
            else parseProc(null);
            break;
        case TokenKind.ifKeyword: parseIf(null); break;
        case TokenKind.whileKeyword: parseWhile(null); break;
        case TokenKind.forKeyword: parseFor(null); break;
        case TokenKind.caseKeyword: parseCase(null); break;
        case TokenKind.equal:
            auto keyword = current_;
            advance();
            parseExpressionCommand("Lit_Equals", keyword);
            break;
        case TokenKind.returnKeyword:
            if (historyTrail_ !is null && returnMode_ != ReturnMode.functionValue) parseCommandWords();
            else parseReturn(null);
            break;
        case TokenKind.breakKeyword:
        case TokenKind.continueKeyword:
            if (historyTrail_ !is null) parseCommandWords();
            else parseShellControl(null);
            break;
        case TokenKind.bang:
            parseNegatedCommand(null);
            break;
        case TokenKind.name:
            if (!completeCommandWord(source_, current_)) {
                parseCommandWords(true, false, retainSyntaxTree_);
                break;
            }
            if (current_.text == "do" || current_.text == "done" || current_.text == "then" ||
                    current_.text == "fi" || current_.text == "esac") {
                auto error = new ParseError("Unexpected word when parsing command");
                error.locate(source_, current_.offset, current_.text.length);
                throw error;
            }
            if (current_.text == "⟦") {
                parseDoubleBracket(null);
            } else if (current_.text == "exit" && historyTrail_ is null) {
                parseShellControl(null);
            } else if (current_.text == "until") {
                parseWhile(null);
            } else if (current_.text == "declare" || current_.text == "typeset" || current_.text == "local") {
                // Lossless inspection observes declaration words as written.
                // The builtin interprets its flags only during execution.
                if (sourceRewrite_ !is null || sourceTokenTape_ !is null) parseCommandWords();
                else parseShellDeclare(null);
            } else if (current_.text == "typed") {
                recordKeyword();
                advance();
                if (current_.kind != TokenKind.procKeyword) throw new ParseError("Expected proc after typed");
                parseProc(null);
            } else if (current_.text == "try") {
                if (sourceRewrite_ !is null || retainSyntaxTree_ ||
                        (sourceTokenTape_ !is null || historyTrail_ !is null) &&
                        (parserOptions_ is null || parserOptions_.get("parse_brace")))
                    parseCommandWords(true, false, retainSyntaxTree_);
                else {
                    advance();
                    parseBlockArgument(collectBlock(), false);
                }
            } else if (current_.text == "call") {
                auto keyword = current_;
                advance();
                parseExpressionCommand("KW_Call", keyword);
            } else if (retainedAssertSyntax()) {
                advance();
                validateExpression(collectBracketedExpression("assert"));
            } else if (current_.text == "shopt") {
                parsedSimple_ = true;
                if (retainSyntaxTree_ || historyTrail_ !is null || sourceRewrite_ !is null || sourceTokenTape_ !is null)
                    parseCommandWords(true, false, retainSyntaxTree_);
                else parseShopt(null);
            } else {
                parseCommandWords(true, false, retainSyntaxTree_);
            }
            break;
        case TokenKind.trueKeyword:
        case TokenKind.falseKeyword:
        case TokenKind.colon:
        case TokenKind.stringValue:
        case TokenKind.doubleQuoted:
        case TokenKind.dollar:
        case TokenKind.slash:
        case TokenKind.at:
            parseCommandWords(true, false, retainSyntaxTree_);
            break;
        default:
            if (isCommandWordToken(current_.kind)) {
                parseCommandWords(true, false, retainSyntaxTree_);
                break;
            }
            throw new ParseError(format("unexpected command token '%s' at byte %s",
                current_.text, current_.offset));
        }
    }

    private size_t parseLogicalLine() {
        do {
            parseStatement();
            if (current_.kind == TokenKind.semicolon) {
                advance();
                if (current_.kind == TokenKind.semicolon) {
                    auto error = new ParseError("Invalid word while parsing command");
                    error.locate(source_, current_.offset);
                    throw error;
                }
            }
        } while (current_.kind != TokenKind.newline && current_.kind != TokenKind.eof);
        return current_.offset;
    }

    private void parseExpressionCommand(string tokenId, Token keyword) {
        auto source = collectRhs();
        if (sourceTokenTape_ !is null)
            sourceTokenTape_.expressionCommand(source_[keyword.offset .. current_.offset], keyword.text, tokenId);
        if (retainSyntaxTree_) {
            auto expression = syntaxExpression(source);
            if (expression !is null) syntaxCommands_ ~= SyntaxNode.record("ExprCommand", [
                SyntaxField("keyword", SyntaxNode.token(tokenId, keyword.text)),
                SyntaxField("e", expression),
            ]);
        } else validateTestList(source);
    }

    private bool strictWordLineHasEffects(size_t start) {
        if (parserOptions_ is null) return false;
        const strictJoin = parserOptions_.get("no_parse_word_join");
        const strictDollar = parserOptions_.get("no_parse_dollar");
        import std.string : stripRight;
        auto line = source_[start .. $];
        const newline = line.indexOf('\n');
        if (newline >= 0) line = line[0 .. newline];
        // A word like foo$fn(x) is invalid before $fn is expanded.
        foreach (i, ch; line) {
            if (ch != '$' || i + 1 >= line.length || !asciiIdentifierStart(line[i + 1])) continue;
            auto end = i + 2;
            while (end < line.length && asciiIdentifierContinue(line[end])) ++end;
            if (end < line.length && line[end] == '(') return true;
        }
        if (!strictJoin && !strictDollar) return false;
        const capture = line.indexOf("$(") >= 0 || line.indexOf('`') >= 0 ||
            line.indexOf("<(") >= 0 || line.indexOf(">(") >= 0;
        const sibling = line.indexOf(';') >= 0 || line.indexOf('|') >= 0 || line.indexOf('&') >= 0;
        if (capture || sibling) {
            if (strictJoin && (line.indexOf('\'') >= 0 || line.indexOf('"') >= 0)) return true;
            if (strictDollar) {
                for (size_t i; i < line.length; ++i) {
                    if (line[i] != '$') continue;
                    if (i + 1 == line.length || !(asciiIdentifierStart(line[i + 1]) ||
                            "0123456789?!@#$*-{[(\"'".indexOf(line[i + 1]) >= 0)) return true;
                    if (line[i + 1] == '$') ++i;
                }
            }
        }
        auto trimmed = line.stripRight();
        if (newline < 0 || (!capture && (!trimmed.length || "\\|&".indexOf(trimmed[$ - 1]) < 0)))
            return false;
        // The rest of a pipeline, continuation or capture can contain the
        // invalid word. Let the command parser find the logical line end.
        const nextLine = cast(ptrdiff_t)start + newline;
        if (strictJoin && lastQuoteOffset_ == -2) {
            const single = lastSyntaxByte(source_, '\'');
            const double_ = lastSyntaxByte(source_, '"');
            lastQuoteOffset_ = single > double_ ? single : double_;
        }
        if (strictDollar && lastDollarOffset_ == -2) lastDollarOffset_ = lastSyntaxByte(source_, '$');
        return (strictJoin && lastQuoteOffset_ > nextLine) || (strictDollar && lastDollarOffset_ > nextLine);
    }

    // Skip only a quote whose delimiter is unambiguous and on this line.
    private static size_t plainSingleLineQuoteLength(string source) {
        const quote = source[0];
        if (source.length >= 3 && source[1] == quote && source[2] == quote) return 0;
        foreach (offset, ch; source[1 .. $]) {
            if (ch == quote) return offset + 2;
            if (ch == '\n' || ch == '\0' ||
                    (quote == '"' && (ch == '\\' || ch == '$' || ch == '`'))) break;
        }
        return 0;
    }

    // Search only for bytes that can require the real parser. Quoting,
    // continuation and compound commands may hide a physical newline.
    private bool sameLineSiblingPossible(size_t start) {
        if (lastSiblingSeparatorOffset_ == -2) {
            import std.algorithm : max;
            lastSiblingSeparatorOffset_ = max(lastSyntaxByte(source_, ';'), lastSyntaxByte(source_, '&'));
        }
        if (cast(ptrdiff_t)start > lastSiblingSeparatorOffset_) return false;
        if (multiline_) return true;
        const end = cast(size_t)lastSiblingSeparatorOffset_ + 1;
        for (size_t offset = start; offset < end; ++offset) {
            switch (source_[offset]) {
            case ';': case '&':
            case '\\': case '`':
            case '(': case '[': case '{': case '|':
                return true;
            case '\'': case '"':
                if (offset != start && source_[offset - 1] != ' ' && source_[offset - 1] != '\t') return true;
                const quoteLength = plainSingleLineQuoteLength(source_[offset .. $]);
                if (!quoteLength) return true;
                offset += quoteLength - 1;
                break;
            case '\xE2':
                auto suffix = source_[offset .. $];
                if (suffix.startsWith("⟦") || suffix.startsWith("∧") || suffix.startsWith("∨")) return true;
                break;
            case '\n':
                return current_.kind == TokenKind.ellipsis || current_.kind == TokenKind.ifKeyword ||
                    current_.kind == TokenKind.forKeyword || current_.kind == TokenKind.whileKeyword ||
                    current_.kind == TokenKind.caseKeyword || current_.kind == TokenKind.procKeyword ||
                    current_.kind == TokenKind.funcKeyword || current_.text == "until" ||
                    current_.text == "function";
            default: break;
            }
        }
        return false;
    }

    // Syntax errors belong to the same logical line as earlier sibling
    // commands. Keep the source suffix intact for continuations and here docs.
    private void validateBeforeExecutingLine(bool alwaysValidate) {
        auto start = current_.offset;
        if (start < checkedSyntaxEnd_) return;
        if (!alwaysValidate && !sameLineSiblingPossible(start) && !mayContainSplice(start) &&
                !strictWordLineHasEffects(start)) {
            if (lastBraceRangeStart_ == -2) lastBraceRangeStart_ = lastBraceRangeStart(source_);
            if (cast(ptrdiff_t)start > lastBraceRangeStart_) return;
        }
        auto suffix = source_[start .. $];
        ProgramParser syntax;
        try {
            syntax = new ProgramParser(suffix, true, returnMode_, false,
                parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_, true,
                ParameterWordMode.none, false, documentPreview_, hereDocumentPolicy_, captureBoundaries_);
            syntax.suppressInitialTimeKeyword_ = suppressInitialTimeKeyword_;
            checkedSyntaxEnd_ = start + syntax.parseLogicalLine();
        } catch (YshError error) {
            auto failure = cast(ParseError)error;
            if (failure is null) {
                failure = new ParseError(error.msg);
                failure.sourceSpan = error.sourceSpan;
            }
            const span = error.sourceSpan;
            if (span.source.ptr >= suffix.ptr && span.source.ptr + span.source.length <= suffix.ptr + suffix.length) {
                failure.sourceSpan = typeof(span).init;
                const offset = cast(size_t)(span.source.ptr - source_.ptr) + span.offset;
                failure.locate(source_, offset, span.length);
            }
            failure.locate(source_, start + (syntax is null ? 0 : syntax.current_.offset));
            throw failure;
        }
    }

    private void parseCommandWords(bool firstWord = true, bool attributeBlock = false, bool captureSyntax = false) {
        const base = edits_ is null ? size_t.max : edits_.offset(source_);
        auto site = base == size_t.max ? null : edits_.command(base + current_.offset);
        parsedSimple_ = current_.kind != TokenKind.breakKeyword && current_.kind != TokenKind.continueKeyword &&
            !(current_.kind == TokenKind.name && current_.text == "exit" && completeCommandWord(source_, current_));
        bool hasTyped;
        HistoryWordSpan[] historyWords;
        RewriteWord[] rewriteWords;
        SyntaxNode[] syntaxWords;
        SyntaxShellBinding[] syntaxBindings;
        SyntaxNode typedSyntax;
        SyntaxNode blockSyntax;
        bool simpleSyntax = captureSyntax && parsedSimple_;
        bool readingBindings = firstWord;
        size_t arrayBinding = size_t.max;
        bool dependencyArgv0 = true;
        bool sudoArgument;
        while (!isEndStatement(current_.kind)) {
            if (readingBindings && !firstWord && sourceTokenTape_ is null && sourceRewrite_ is null) {
                if (auto end = indexedBindingEnd()) {
                    if (arrayBinding == size_t.max) arrayBinding = current_.offset;
                    simpleSyntax = false;
                    moveTo(end);
                    continue;
                }
            }
            if (auto initializer = shellArrayInitializerOpen()) {
                simpleSyntax = false;
                if (readingBindings) arrayBinding = current_.offset;
                if (hasTyped) throw new ParseError("Unexpected words after typed arguments");
                auto start = current_.offset;
                if (sourceTokenTape_ !is null) sourceTokenTape_.token(source_[start .. initializer], "Lit_VarLike");
                moveTo(initializer);
                size_t end;
                readShellArrayElements(null, &end);
                // Declaration operands are simple words. The reference
                // retains the initializer without visiting its elements.
                if (sourceRewrite_ !is null) rewriteWords ~= RewriteWord(source_[start .. end]);
                if (historyTrail_ !is null) historyWords ~= historyWordSpan(start, end);
                firstWord = false;
            } else if (!(firstWord && current_.kind == TokenKind.leftBracket) && atTypedArguments()) {
                // A leading [ names a command. Only a following argument
                // can start a lazy expression list such as assert [x > 0].
                if (sourceRewrite_ !is null && parserOptions_ !is null && current_.kind == TokenKind.leftParen &&
                        !parserOptions_.get("parse_paren"))
                    sourceRewrite_.unsupported(source_, current_.offset, "typed command arguments in OSH mode");
                if (hasTyped) throw new ParseError("Unexpected second typed argument list");
                hasTyped = true;
                // Attached brackets can also be part of an ordinary shell word.
                if (current_.kind == TokenKind.leftBracket && !spaceBeforeArguments()) simpleSyntax = false;
                if (site !is null) site.opening = base + current_.offset;
                parseCommandArguments(simpleSyntax ? &typedSyntax : null);
                if (typedSyntax is null) simpleSyntax = false;
            } else if (current_.kind == TokenKind.leftBrace && (hasTyped || !compactBraceArgument())) {
                const opening = current_.offset;
                if (parserOptions_ !is null && !parserOptions_.get("parse_brace")) {
                    if (sourceRewrite_ !is null)
                        sourceRewrite_.unsupported(source_, opening, "a literal command block argument in OSH mode");
                    // OSH can treat the braces as ordinary arguments. A block
                    // parse cannot certify either token boundary in that mode.
                    if (sourceTokenTape_ !is null) sourceTokenTape_.token(source_[opening .. opening + 1], null);
                }
                // Grease traverses command words, leaving the block operand alone.
                auto body = collectBlock();
                const closing = lastBlockEnd_ - 1;
                if (site !is null) site.add("block", base + opening, base + opening, base + closing + 1);
                simpleSyntax = simpleSyntax && syntaxWords.length != 0 &&
                    (parserOptions_ is null || parserOptions_.get("parse_brace"));
                SyntaxNode[] children;
                parseNestedProgram(body, attributeBlock, returnMode_, false, simpleSyntax ? &children : null);
                if (simpleSyntax) {
                    auto group = syntaxBraceGroup(source_[opening + 1 .. closing], children);
                    blockSyntax = syntaxLiteralBlock(group, opening, closing);
                    simpleSyntax = blockSyntax !is null;
                }
                if (!isEndStatement(current_.kind)) throw new ParseError("Unexpected words after block argument");
                break;
            } else {
                if (hasTyped) throw new ParseError("Unexpected words after typed arguments");
                auto start = current_.offset;
                size_t end;
                BraceWordPart[] sourceParts;
                bool inspectDependency = activeDependencies !is null && (dependencyArgv0 || sudoArgument);
                bool observeSource = inspectDependency || sourceRewrite_ !is null || sourceTokenTape_ !is null;
                auto parts = readCommandWord(null, firstWord, firstWord ? WordUse.command : WordUse.argument,
                    true, readingBindings || historyTrail_ !is null || observeSource || simpleSyntax || site !is null ? &end : null,
                    simpleSyntax || observeSource ? &sourceParts : null);
                if (readingBindings) {
                    string name, value;
                    if (!firstWord && (source_[start .. end] == "break" || source_[start .. end] == "continue" ||
                            source_[start .. end] == "return" || source_[start .. end] == "exit"))
                        throw new ParseError("Control flow shouldn't have environment bindings");
                    readingBindings = splitTempBinding(source_[start .. end], name, value);
                    if (!readingBindings && sourceTokenTape_ !is null &&
                            name.length && name[$ - 1] == '+' && isShellVariableName(name[0 .. $ - 1]))
                        readingBindings = true;
                    if (!readingBindings && arrayBinding != size_t.max)
                        rejectArrayBinding(arrayBinding);
                }
                if (site !is null && end > start) {
                    if (firstWord && lastWordStatic_ && parts.length == 1) site.name = parts[0];
                    site.add(firstWord ? "command" : "word", base + start, base + start, base + end);
                    if (lastWordStatic_ && parts.length == 1) {
                        site.fields[$ - 1].literal = true;
                        site.fields[$ - 1].word = parts[0];
                    }
                    site.wordsEnd = site.insertion = base + end;
                }
                if (sourceRewrite_ !is null) rewriteWords ~= RewriteWord(source_[start .. end], sourceParts);
                if (sourceTokenTape_ !is null && end > start)
                    sourceTokenTape_.word(source_[start .. end], sourceParts);
                if (inspectDependency) {
                    string name, value;
                    auto spelling = source_[start .. end];
                    if (!dependencyArgv0 || !splitTempBinding(spelling, name, value)) {
                        bool staticWord = lastWordStatic_ && parts.length == 1 &&
                            (!sourceParts.length || sourceParts[0].token.kind != TokenKind.tilde) &&
                            !detectBraceWord(sourceParts).present;
                        if (staticWord) {
                            auto kind = builtinKind(parts[0]);
                            if (sudoArgument || kind == BuiltinKind.none || kind == BuiltinKind.privateBuiltin)
                                activeDependencies.addProgram(parts[0]);
                        } else activeDependencies.dynamicWords ~= spelling;
                        sudoArgument = dependencyArgv0 && staticWord && parts[0] == "sudo";
                        dependencyArgv0 = false;
                    }
                }
                if (simpleSyntax) {
                    string name, value;
                    if (!syntaxWords.length && splitTempBinding(source_[start .. end], name, value) &&
                            sourceParts.length >= 2 && sourceParts[0].source == name &&
                            sourceParts[1].source == "=") {
                        auto rhs = value.length ? syntaxWord(sourceParts[2 .. $], &syntaxCapture, SyntaxTilde.assignment)
                            : SyntaxNode.group("rhs_word.Empty", []);
                        syntaxBindings ~= SyntaxShellBinding(SyntaxNode.token("Lit_VarLike", name ~ "="), name, rhs);
                    } else {
                        auto node = syntaxWord(sourceParts, &syntaxCapture);
                        if (node is null) simpleSyntax = false;
                        else syntaxWords ~= node;
                    }
                }
                if (historyTrail_ !is null) {
                    string name, value;
                    if (historyWords.length || !splitTempBinding(source_[start .. end], name, value))
                        historyWords ~= historyWordSpan(start, end);
                }
                if (firstWord) {
                    attributeBlock = lastWordStatic_ && parts.length == 1 && attributeCommandName(parts[0]);
                    firstWord = false;
                }
            }
        }
        if (historyTrail_ !is null) historyTrail_.words = historyWords;
        if (sourceRewrite_ !is null) {
            sourceRewrite_.command(rewriteWords,
                (string quoted) {
                    QuotedRewritePart[] parts;
                    evaluateDoubleQuoted(quoted, null, QuoteContext.doubleQuoted, null, &parts);
                    return parts;
                },
                (string capture) { return rewriteShellSource(capture, parserOptions_, true); });
        }
        if (simpleSyntax) {
            if (syntaxBindings.length || typedSyntax !is null || blockSyntax !is null)
                syntaxCommands_ ~= syntaxBoundCommand(syntaxWords, syntaxBindings, typedSyntax, blockSyntax);
            else if (syntaxWords.length) syntaxCommands_ ~= SyntaxNode.group("C", syntaxWords);
        }
    }

    private SyntaxNode syntaxLiteralBlock(SyntaxNode group, size_t opening, size_t closing) {
        if (group is null || captureBoundaries_ is null) return null;
        size_t left, right;
        if (!captureBoundaries_.syntaxOffset(source_, opening, left) ||
                !captureBoundaries_.syntaxOffset(source_, closing, right) || left >= right)
            return null;
        auto original = captureBoundaries_.source;
        const physicalLineStart = cast(size_t)(original[0 .. left].lastIndexOf('\n') + 1);
        return SyntaxNode.record("LiteralBlock", [
            SyntaxField("brace_group", group),
            SyntaxField("code_str", SyntaxNode.leaf(literalBlockCode(left - physicalLineStart, original[left + 1 .. right]))),
        ]);
    }

    private HistoryWordSpan historyWordSpan(size_t start, size_t end) const {
        return HistoryWordSpan(historySourceOffset_ + start, historySourceOffset_ + end);
    }

    private void parseHistoryFragment(string source, size_t offset, ReturnMode mode, bool attributeScope,
            bool multiline, bool suppressTime = false) {
        auto fragment = new ProgramParser(source, true, mode, false, parserOptions_, variableChecker_,
            attributeScope, multiline, &spliceSyntax_, true, ParameterWordMode.none, false,
            null, hereDocumentPolicy_);
        fragment.historyTrail_ = historyTrail_;
        fragment.historySourceOffset_ = historySourceOffset_ + offset;
        fragment.suppressInitialTimeKeyword_ = suppressTime;
        fragment.parse();
    }

    private void parseProgram(string source) {
        parseBlockArgument(source, attributeScope_);
    }

    private void parseBlockArgument(string source, bool attributeScope) {
        parseNestedProgram(source, attributeScope, returnMode_);
    }

    private void parseNestedProgram(string source, bool attributeScope, ReturnMode mode, bool rewriteChild = true,
            SyntaxNode[]* tree = null) {
        const sourceSlice = source.length && source.ptr >= source_.ptr &&
            source.ptr + source.length <= source_.ptr + source_.length;
        if (historyTrail_ !is null && sourceSlice) {
            parseHistoryFragment(source, cast(size_t)(source.ptr - source_.ptr), mode, attributeScope, multiline_);
            return;
        }
        if (trackSyntaxCursor_ && sourceSlice) {
            auto nested = new ProgramParser(source, true, mode, false, parserOptions_,
                variableChecker_, attributeScope, multiline_, &spliceSyntax_, true, ParameterWordMode.none, true,
                documentPreview_, hereDocumentPolicy_);
            try {
                nested.advance();
                nested.parse();
            } catch (YshError error) {
                auto restart = nested.syntaxFailure().nextLine(source);
                auto offset = cast(size_t)(source.ptr - source_.ptr) + restart;
                // A slice can end before its enclosing line's delimiter.
                nestedSyntaxRestart_ = restart == source.length && source[$ - 1] != '\n' ?
                    SyntaxCursor(offset).nextLine(source_) : offset;
                throw error;
            }
            return;
        }
        .parseProgram(source, mode, parserOptions_, variableChecker_, attributeScope, multiline_, false, &spliceSyntax_,
            documentPreview_, hereDocumentPolicy_, captureBoundaries_, tree, null, rewriteChild ? sourceRewrite_ : null,
            sourceTokenTape_ !is null && sourceTokenTape_.containsStart(source) ? sourceTokenTape_ : null, true);
    }

    private SyntaxCursor syntaxFailure() const {
        if (nestedSyntaxRestart_ != size_t.max) return SyntaxCursor(nestedSyntaxRestart_, true);
        if (lexer_.newlineErrorOffset) return SyntaxCursor(lexer_.newlineErrorOffset, true);
        const newline = !readingToken_ && current_.kind == TokenKind.newline;
        // On a syntax error, the current newline may belong to a rejected
        // header. Recovery starts after that physical line, before its bodies.
        const atEnd = lexer_.offset == source_.length && (readingToken_ || current_.kind == TokenKind.eof);
        auto primary = SyntaxCursor(newline ? current_.offset + 1 : lexer_.offset, newline, atEnd);
        return scannedSyntax_.offset > primary.offset ||
            (scannedSyntax_.offset == primary.offset && scannedSyntax_.atEnd) ? scannedSyntax_ : primary;
    }

    private void executeProgram(string source, Memory mem) {
        .executeProgram(source, mem, attributeScope_, multiline_, null, false, &spliceSyntax_, false, hereDocumentPolicy_);
    }

    // Library callers already accept this named assertion form under the
    // default OSH options, where [ would otherwise be an ordinary word.
    private bool retainedAssertSyntax() {
        return current_.text == "assert" &&
            (parserOptions_ is null || !parserOptions_.get("parse_bracket")) &&
            lexer_.peek(&spliceSyntax_).kind == TokenKind.leftBracket;
    }

    private static bool attributeCommandName(string name) {
        // Only mixed-case names beginning with a capital introduce
        // attribute syntax. The lowercase haynode builtin uses const.
        if (!name.length || name[0] < 'A' || name[0] > 'Z') return false;
        foreach (character; name) if (character >= 'a' && character <= 'z') return true;
        return false;
    }

    private Value evaluate(string source, Memory mem) {
        return .evaluate(source, mem, &spliceSyntax_);
    }

    private Value evaluateTestList(string source, Memory mem) {
        return .evaluateTestList(source, mem, &spliceSyntax_);
    }

    private void validateTestList(string source) {
        .validateTestList(source, parserOptions_, &spliceSyntax_, edits_ is null ? null : captureBoundaries_);
    }

    private void validateExpression(string source) {
        .validateExpression(source, parserOptions_, &spliceSyntax_, false, edits_ is null ? null : captureBoundaries_);
    }

    private auto parseTypedArguments(string source, bool validateNested = false, SyntaxNode* singleSyntax = null) {
        return .parseTypedArguments(source, validateNested, parserOptions_, &spliceSyntax_, singleSyntax,
            null, singleSyntax !is null ? &syntaxCapture : null, captureBoundaries_);
    }

    private bool atTypedArguments() {
        return current_.kind == TokenKind.leftParen ||
            (current_.kind == TokenKind.leftBracket && (parserOptions_ is null || parserOptions_.get("parse_bracket")));
    }

    private bool spaceBeforeArguments() const {
        return current_.offset > 0 &&
            (source_[current_.offset - 1] == ' ' || source_[current_.offset - 1] == '\t');
    }

    private auto parseCommandArguments(SyntaxNode* syntax = null) {
        const opening = current_.offset;
        string arguments;
        const inspect = retainSyntaxTree_ || sourceTokenTape_ !is null;
        if (current_.kind == TokenKind.leftParen) {
            if (!spaceBeforeArguments()) {
                auto error = new ParseError(parserOptions_ !is null && parserOptions_.get("parse_at")
                    ? "Space required before (" : "Unexpected left paren (might need a space before it)");
                error.locate(source_, opening);
                throw error;
            }
            if (inspect && source_[opening .. $].startsWith("((")) {
                auto error = new ParseError("Invalid word while parsing command line (Id.Op_DLeftParen)");
                error.locate(source_, opening, 2);
                throw error;
            }
            arguments = collectParenthesizedExpression(true, null, true);
            if (inspect && !arguments[1 .. $ - 1].strip(" \t").length) {
                auto error = new ParseError("Empty arg list not allowed");
                error.locate(source_, opening);
                throw error;
            }
        } else {
            size_t end;
            collectBracketedExpression("lazy argument list", end, true);
            arguments = source_[opening .. end];
            if (sourceTokenTape_ !is null) sourceTokenTape_.expressionSpan(arguments);
        }
        return .parseTypedArguments(arguments, true, parserOptions_, &spliceSyntax_, null, syntax,
            syntax !is null ? &syntaxCapture : null, captureBoundaries_);
    }

    private static size_t debugWordLength(string source, Token token) {
        if (token.kind == TokenKind.doubleQuoted || token.kind == TokenKind.stringValue) return 1;
        if (token.kind == TokenKind.dollar && token.offset + 1 < source.length) {
            auto next = source[token.offset + 1];
            if (asciiIdentifierStart(next)) {
                auto end = token.offset + 2;
                while (end < source.length && asciiIdentifierContinue(source[end])) ++end;
                return end - token.offset;
            }
            if ("{([0123456789?!@#$*-".indexOf(next) >= 0) return 2;
        }
        // ShCommand's literal token includes the punctuation that the D
        // parser splits into individual tokens for expressions.
        auto end = token.offset;
        while (end < source.length) {
            auto byte_ = cast(ubyte)source[end];
            if (byte_ < 128 && !asciiIdentifierContinue(source[end]) &&
                    source[end] != '-' && source[end] != '.') break;
            ++end;
        }
        return end == token.offset ? token.text.length : end - token.offset;
    }

    void execute(Memory mem, bool commandSubstitution = false) {
        assert(!syntaxOnly_);
        activeMemory_ = mem;
        allowProcessReplacement_ = mem.canReplaceProcess;
        auto previousReplacement = mem.canReplaceProcess;
        mem.canReplaceProcess = false;
        scope (exit) mem.canReplaceProcess = previousReplacement;
        // Command aliases expand while parsing, not while invoking arbitrary
        // argument words. Definitions following a semicolon become visible
        // only on the next source line, as in the inherited alias tests.
        visibleAliases_ = mem.aliases.dup;
        skipEndStatements(true, true);

        while (current_.kind != TokenKind.eof) {
            checkCommandStart();
            validateBeforeExecutingLine(mem.evaluatingStartup || validateAllLogicalLines_);
            mem.traps.runPending(mem);
            mem.jobs.reapDeferredHereInputs(mem);
            mem.setSourcePosition(source_, current_.offset, debugWordLength(source_, current_));
            if (!mem.evaluatingStartup && !mem.options.get("interactive") && mem.options.get("noexec")) {
                parseProgram(source_[current_.offset .. $]);
                return;
            }
            bool firstCommand = !executedCommand_;
            executedCommand_ = true;
            auto substitutions = new ProcessSubstitutionScope(mem);
            scope (failure) substitutions.finish();
            scope (success) finishProcessSubstitutions(substitutions, mem);
            CommandScanner statement;
            if (tryMultiline(mem)) { skipEndStatements(true); continue; }
            if (tryExecuteAsync(mem, statement)) { skipEndStatements(true); continue; }
            if (tryExecuteAndOr(mem, statement)) {
                // Each eligible command owns its errexit decision. A failed
                // nonfinal operand and a negated final operand stay exempt.
                skipEndStatements(true);
                continue;
            }
            if (tryTime(mem)) {
                // The timed pipeline's eligible leaves own errexit/ERR.
                skipEndStatements(true);
                continue;
            }
            if (tryExecuteTopLevelPipeline(mem, statement)) {
                finishProcessSubstitutions(substitutions, mem);
                checkErrexit(mem);
                skipEndStatements(true);
                continue;
            }
            if (tryParseShellFunction(mem)) { skipEndStatements(true); continue; }
            if (tryExecuteTopLevelRedirect(mem, null, commandSubstitution && firstCommand, &statement)) {
                finishProcessSubstitutions(substitutions, mem);
                if (!redirectStatusChecked_) checkErrexit(mem);
                skipEndStatements(true);
                continue;
            }
            if (tryExpandCommandAlias(mem)) {
                skipEndStatements(true);
                continue;
            }
            bool leafStatus = current_.kind != TokenKind.leftBrace && current_.kind != TokenKind.ifKeyword &&
                current_.kind != TokenKind.forKeyword && current_.kind != TokenKind.whileKeyword &&
                current_.kind != TokenKind.caseKeyword && current_.kind != TokenKind.funcKeyword && current_.kind != TokenKind.procKeyword &&
                !(current_.kind == TokenKind.name && current_.text == "until");
            // DEBUG runs on the case subject and on its selected commands.
            // The subshell itself reports status but does not dispatch DEBUG.
            if ((leafStatus && current_.kind != TokenKind.leftParen) || current_.kind == TokenKind.caseKeyword)
                mem.traps.runDebug(mem);
            const statementStart = current_.offset;
            try {
                if (tryBareDeclaration(mem) || tryRetainedAssignment(mem)) {
                    finishProcessSubstitutions(substitutions, mem);
                    checkErrexit(mem);
                    skipEndStatements(true);
                    continue;
                }
            } catch (WordExpansionFailure error) {
                failWordExpansion(mem, error, statementStart);
                finishProcessSubstitutions(substitutions, mem);
                checkErrexit(mem);
                skipEndStatements(true);
                continue;
            }

            switch (current_.kind) {
            case TokenKind.leftParen:
                parseSubshell(mem);
                break;
            case TokenKind.leftBrace:
                auto body = collectBlock();
                parseProgram(body);
                executeProgram(body, mem);
                break;
            case TokenKind.leftBracket: parseDoubleBracket(mem); break;
            case TokenKind.varKeyword:
                parseDeclaration(mem, false);
                mem.lastStatus = 0;
                break;
            case TokenKind.constKeyword:
                parseDeclaration(mem, true);
                mem.lastStatus = 0;
                break;
            case TokenKind.setvarKeyword:
                parseMutation(mem, AssignmentScope.local);
                mem.lastStatus = 0;
                break;
            case TokenKind.setglobalKeyword:
                parseMutation(mem, AssignmentScope.global);
                mem.lastStatus = 0;
                break;
            case TokenKind.funcKeyword:
                parseFunction(mem);
                mem.lastStatus = 0;
                break;
            case TokenKind.procKeyword:
                parseProc(mem);
                mem.lastStatus = 0;
                break;
            case TokenKind.returnKeyword:
                parseReturn(mem);
                break;
            case TokenKind.ifKeyword:
                parseIf(mem);
                break;
            case TokenKind.whileKeyword:
                parseWhile(mem);
                break;
            case TokenKind.forKeyword:
                parseFor(mem);
                break;
            case TokenKind.caseKeyword:
                parseCase(mem);
                break;
            case TokenKind.breakKeyword:
            case TokenKind.continueKeyword:
                parseShellControl(mem);
                break;
            case TokenKind.trueKeyword:
            case TokenKind.falseKeyword:
            case TokenKind.colon:
                parseCommandInvocation(mem);
                break;
            case TokenKind.equal:
                parseExpressionDisplay(mem);
                break;
            case TokenKind.name:
                if (!completeCommandWord(source_, current_)) { parseCommandInvocation(mem); break; }
                if (current_.text == "⟦") { parseDoubleBracket(mem); break; }
                if (current_.text == "until") { parseWhile(mem); break; }
                if (current_.text == "exit") { parseShellControl(mem); break; }
                if (current_.text == "declare" || current_.text == "typeset" || current_.text == "local") {
                    try { parseShellDeclare(mem); }
                    catch (WordExpansionFailure error) { failWordExpansion(mem, error, statementStart); }
                    break;
                }
                if (current_.text == "typed") {
                    advance();
                    if (current_.kind != TokenKind.procKeyword) throw new ParseError("Expected proc after typed");
                    parseProc(mem);
                    break;
                }
                // These names are ordinary builtins in the reference even
                // when they have a dedicated parser path in the D evaluator.
                if ((mem.pureEvaluation || mem.runningHay) && current_.text != "call") {
                    parseCommandInvocation(mem);
                    break;
                }
                if (current_.text == "try") {
                    parseTry(mem);
                    break;
                }
                if (current_.text == "error") {
                    parseErrorBuiltin(mem);
                    break;
                }
                if (current_.text == "failed") {
                    advance();
                    if (!isEndStatement(current_.kind)) {
                        consumeStatement();
                        mem.lastStatus = 2;
                    } else {
                        auto code = mem.get("_error").dictValue.find("code");
                        mem.lastStatus = code !is null && code.integerValue != 0 ? 0 : 1;
                    }
                    break;
                }
                if (retainedAssertSyntax()) {
                    advance();
                    auto expression = collectBracketedExpression("assert");
                    if (mem.pureEvaluation) mem.lastStatus = mem.rejectPureCommand("assert");
                    else {
                        import yshd.expr : assertValue;
                        auto arguments = parseTypedArguments("[" ~ expression ~ "]").eval(mem);
                        assertValue(arguments.positional[0], mem);
                        mem.lastStatus = 0;
                    }
                    break;
                }
                if (current_.text == "json" || current_.text == "json8") {
                    parseJson(mem);
                    break;
                }
                if (current_.text == "pp") {
                    parsePrettyPrint(mem);
                    break;
                }
                if (current_.text == "call") {
                    parseCall(mem);
                    break;
                }
                parseCommandInvocation(mem);
                break;
            case TokenKind.bang:
                parseNegatedCommand(mem);
                // Negation is exempt even when ! true returns nonzero.
                skipEndStatements(true);
                continue;
            case TokenKind.stringValue:
            case TokenKind.doubleQuoted:
            case TokenKind.dollar:
            case TokenKind.slash:
            case TokenKind.at:
                parseCommandInvocation(mem);
                break;
            default:
                if (isCommandWordToken(current_.kind)) { parseCommandInvocation(mem); break; }
                throw new ParseError(format(
                    "unexpected command token '%s' at byte %s",
                    current_.text, current_.offset));
            }

            if (leafStatus) {
                finishProcessSubstitutions(substitutions, mem);
                checkErrexit(mem);
            }
            skipEndStatements(true);
        }
    }

    private static void finishProcessSubstitutions(ProcessSubstitutionScope substitutions, Memory mem) {
        auto statuses = substitutions.finish();
        if (!statuses.length) return;
        mem.processSubStatus = statuses;
        if (mem.lastStatus == 0 && mem.options.get("process_sub_fail")) {
            foreach_reverse (status; statuses) if (status != 0) {
                mem.lastStatus = status;
                break;
            }
        }
    }

    private static void checkErrexit(Memory mem) {
        auto status = mem.lastStatus;
        auto location = mem.currentCommandLocation;
        mem.traps.runErr(mem);
        if (mem.errexit && mem.errexitSuppression == 0 && mem.lastStatus != 0) {
            throw new Errexit(status, "", location);
        }
    }

    private void parseSet(Memory mem) {
        advance();
        string[] words;
        while (!isEndStatement(current_.kind)) words ~= readCommandWord(mem);
        runSet(words, mem);
    }

    private void runSet(string[] words, Memory mem) {
        if (!words.length) {
            mem.lastStatus = printDeclaredVariables("set", [], ShellDeclarationFlags.init, mem);
            return;
        }
        struct Change { string name; bool enabled; }
        Change[] traditional, shopt;
        size_t index;
        bool singleDash, replaceArguments;
        for (; index < words.length; ++index) {
            auto word = words[index];
            if (word == "--" || word == "-") {
                singleDash = word == "-";
                replaceArguments = true;
                ++index;
                break;
            }
            if (word == "+") continue;
            if (word.length < 2 || (word[0] != '-' && word[0] != '+')) {
                replaceArguments = true;
                break;
            }
            auto enabled = word[0] == '-';
            foreach (flagIndex, flag; word[1 .. $]) {
                if (flag == 'o' || flag == 'O') {
                    if (flagIndex + 2 != word.length)
                        throw new UsageError("set: expected an option name after -" ~ flag);
                    if (++index == words.length) {
                        mem.outputFile.write(mem.options.renderSetOptions());
                        mem.lastStatus = 0;
                        return;
                    }
                    auto change = Change(words[index], enabled);
                    if (flag == 'o') traditional ~= change;
                    else shopt ~= change;
                } else traditional ~= Change(ShellOptions.shortName(flag), enabled);
            }
        }
        foreach (change; traditional) mem.setOldOption(change.name, change.enabled);
        foreach (change; shopt) mem.options.set(change.name, change.enabled);
        if (singleDash) {
            mem.setOldOption("xtrace", false);
            mem.setOldOption("verbose", false);
        }
        if (replaceArguments) mem.shellArguments = words[index .. $].dup;
        mem.lastStatus = 0;
    }

    private void parseNegatedCommand(Memory mem) {
        auto keyword = current_;
        if (sourceTokenTape_ !is null) sourceTokenTape_.token(source_[keyword.offset .. keyword.offset + 1], "KW_Bang");
        advance();
        auto start = current_.offset;
        Token unsupported;
        auto command = collectNegatedCommand(unsupported);
        if (command.length == 0) throw new YshError("! requires a command");
        if (retainSyntaxTree_) {
            auto child = syntaxCommandList(parseSyntaxFragment(command));
            if (child !is null) {
                auto negated = SyntaxNode.token("KW_Bang", keyword.text);
                if (child.label == "command.Pipeline") {
                    if (child.fields[0].name == "children") {
                        child.fields = [SyntaxField("negated", negated)] ~ child.fields;
                        syntaxCommands_ ~= child;
                    }
                } else syntaxCommands_ ~= syntaxOperators("command.Pipeline", [child], null, negated);
            }
        } else if (sourceTokenTape_ !is null) parseNestedProgram(command, attributeScope_, returnMode_);
        else parseProgram(command);
        if (syntaxOnly_) return;
        if (unsupported.kind == TokenKind.pipeAmp) rejectPipeAmp(unsupported, start);
        mem.lastArgument = "";
        executeShellCondition(command, mem);
        mem.lastStatus = mem.lastStatus == 0 ? 1 : 0;
    }

    // A disabled-errexit construct has its own option view. A permanent
    // `set -e` or `set +e` inside it still takes effect after this view ends.
    private void executeShellCondition(string command, Memory mem, bool commandList = false) {
        if (mem.errexit && mem.options.get("strict_errexit")) {
            auto conditional = new ProgramParser(command, true, returnMode_, false,
                parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
            auto kind = conditional.manyStatusCommandKind(commandList);
            if (kind.length)
                throw new FatalRuntimeError("Command conditionals should only have one status, not " ~
                    kind ~ " (strict_errexit, OILS-ERR-300)");
        }
        enum failureOption = ShellOptions.number("errexit");
        size_t[3] masked = [failureOption, commandSubOption, processSubOption];
        auto options = mem.options.get("strict_errexit") ? masked[] : masked[0 .. 1];
        mem.options.push(options, false);
        ++mem.errexitSuppression;
        scope (exit) {
            --mem.errexitSuppression;
            mem.options.pop(options);
        }
        executeProgram(command, mem);
    }

    /// Negation owns shell source, not an expression RHS. In particular, a
    /// slash following > is a redirect word rather than an Eggex delimiter.
    private string collectNegatedCommand(out Token unsupported) {
        auto start = current_.offset;
        auto scanner = commandScannerAt(start);
        int depth;
        bool timedStage;
        size_t end;
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof || (!depth && isEndStatement(token.kind))) {
                end = token.offset;
                break;
            }
            if (!depth && token.timingPrefix) timedStage = true;
            if (!depth && !timedStage && token.kind == TokenKind.pipeAmp && unsupported.kind == TokenKind.eof)
                unsupported = token;
            adjustDepth(depth, token);
        }
        auto command = commandFragment(start, 0, end, scanner);
        if (!scanner.documents().length) moveTo(start + end);
        else while (current_.kind != TokenKind.eof && current_.offset < start + end) advance();
        return command;
    }

    /// osh/cmd_eval.py:_HasManyStatuses unwraps redirects and singleton
    /// pipelines, and accepts Simple, DBracket and DParen commands. Reuse
    /// structural command scanning so pipes in words, substitutions and
    /// compound bodies do not become pipeline stages here.
    private string manyStatusCommandKind(bool commandList = false) {
        auto start = current_.offset;
        auto scanner = commandScannerAt(start);
        Token[] andOr;
        bool pipeline;
        int depth;
        size_t end;
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof || (!depth && isEndStatement(token.kind))) {
                end = token.offset;
                break;
            }
            if (!depth && isPipelineOperator(token.kind)) pipeline = true;
            if (!depth && (token.kind == TokenKind.andIf || token.kind == TokenKind.orIf)) andOr ~= token;
            adjustDepth(depth, token);
        }
        if (commandList) {
            Token trailing;
            do { trailing = scanner.next(); }
            while (trailing.kind == TokenKind.newline || trailing.kind == TokenKind.semicolon);
            if (trailing.kind != TokenKind.eof)
                throw new FatalRuntimeError("strict_errexit only allows a single command. Hint: use 'try'.");
        }
        if (andOr.length) {
            size_t begin;
            foreach (index; 0 .. andOr.length + 1) {
                auto finish = index < andOr.length ? andOr[index].offset : end;
                auto child = new ProgramParser(commandFragment(start, begin, finish, scanner),
                    true, returnMode_, false, parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
                auto kind = child.manyStatusCommandKind();
                if (kind.length) return kind;
                if (index < andOr.length) begin = finish + andOr[index].text.length;
            }
            return "";
        }
        if (timeKeywordEnd(source_, current_)) return "TimeBlock";
        if (pipeline) return "Pipeline";

        string childSource;
        if (tryExecuteTopLevelRedirect(null, &childSource)) {
            if (!childSource.strip().length) return "ShAssignment";
            auto child = new ProgramParser(childSource, true, returnMode_, false,
                parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
            return child.manyStatusCommandKind();
        }
        switch (current_.kind) {
        case TokenKind.bang:
            advance();
            return manyStatusCommandKind();
        case TokenKind.leftBrace: return "BraceGroup";
        case TokenKind.leftParen:
            return arithmeticCommandEnd(source_, current_.offset) ? "" : "Subshell";
        case TokenKind.ifKeyword: return "If";
        case TokenKind.whileKeyword: return "WhileUntil";
        case TokenKind.forKeyword: return "ForEach";
        case TokenKind.caseKeyword: return "Case";
        case TokenKind.returnKeyword:
        case TokenKind.breakKeyword:
        case TokenKind.continueKeyword: return "ControlFlow";
        case TokenKind.varKeyword:
        case TokenKind.constKeyword: return "VarDecl";
        case TokenKind.setvarKeyword:
        case TokenKind.setglobalKeyword: return "Mutation";
        case TokenKind.funcKeyword: return "YshFunc";
        case TokenKind.procKeyword: return "Proc";
        case TokenKind.equal: return "Expr";
        default: break;
        }
        if (current_.kind == TokenKind.name && completeCommandWord(source_, current_)) {
            if (current_.text == "until") return "WhileUntil";
            if (current_.text == "exit") return "ControlFlow";
            ShellFunctionDefinition definition;
            auto functionParser = new ProgramParser(source_[current_.offset .. $], true,
                returnMode_, false, parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_, true,
                ParameterWordMode.none, false, null, hereDocumentPolicy_);
            if (functionParser.scanShellFunction(definition)) return "ShFunction";
            if (tryRetainedAssignment(null)) return "ShAssignment";
            // A pure assignment has its own AST variant; environment bindings
            // followed by a command still form command.Simple.
            while (!isEndStatement(current_.kind)) {
                auto words = readCommandWord(null, true);
                string name, value;
                if (words.length != 1 || !lastWordStatic_ || !splitTempBinding(words[0], name, value)) return "";
            }
            return "ShAssignment";
        }
        return "";
    }

    /// osh/cmd_parse.py:_MaybeExpandAliases. A trailing space permits
    /// expansion of the next original word. The alias text itself is parsed
    /// only after that scan, so it cannot consume a following operand twice.
    private bool tryExpandCommandAlias(Memory mem, void delegate()* prepared = null) {
        if (!visibleAliases_.length || !mem.options.get("expand_aliases") ||
                current_.kind != TokenKind.name) return false;
        const statementStart = current_.offset;
        auto invocation = new ProgramParser(source_[statementStart .. $], true,
            returnMode_, false, parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
        invocation.collectTempBindingSources();
        auto commandStart = invocation.current_.offset;
        string expanded;
        Memory.ActiveAlias[] aliases;
        while (!isEndStatement(invocation.current_.kind)) {
            auto start = invocation.current_.offset;
            auto end = start;
            while (end < invocation.source_.length &&
                    " \t\r\n;|&()<>}".indexOf(invocation.source_[end]) < 0) ++end;
            auto name = invocation.source_[start .. end];
            auto value = name in visibleAliases_;
            if (value is null) break;
            bool quoted;
            foreach (ch; name) if ("'\"\\$\x60".indexOf(ch) >= 0) quoted = true;
            if (quoted || !name.length || invocation.atTypedArguments() ||
                    invocation.current_.kind == TokenKind.leftBrace) break;
            auto key = Memory.ActiveAlias(name, aliases.length);
            import std.algorithm : canFind;
            if (mem.aliasExpansionStack.canFind(key)) break;
            size_t wordEnd;
            invocation.readCommandWord(null, aliases.length == 0, WordUse.argument, true, &wordEnd);
            if (wordEnd != end) return false;
            aliases ~= key;
            expanded ~= *value;
            if (!(*value).endsWith(" ")) {
                expanded ~= " ";
                break;
            }
        }
        if (!aliases.length) return false;
        const remainder = invocation.current_.offset;
        while (!isEndStatement(invocation.current_.kind)) {
            if (invocation.atTypedArguments() || invocation.current_.kind == TokenKind.leftBrace) return false;
            invocation.readCommandWord(null);
        }
        const statementEnd = statementStart + invocation.current_.offset;
        auto body = expanded ~ invocation.source_[remainder .. invocation.current_.offset];
        if (body.strip().startsWith(";")) throw new ParseError("Unexpected ; in alias expansion");
        auto expandedSource = invocation.source_[0 .. commandStart] ~ body;
        const previous = mem.aliasExpansionStack.length;
        mem.aliasExpansionStack ~= aliases;
        scope (exit) mem.aliasExpansionStack.length = previous;
        if (prepared is null) {
            .executeProgram(expandedSource, mem, attributeScope_, multiline_, redirectionOwner_, false, &spliceSyntax_);
        } else {
            auto child = new ProgramParser(expandedSource, false, returnMode_, false,
                parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
            child.visibleAliases_ = visibleAliases_.dup;
            child.redirectionOwner_ = redirectionOwner_;
            auto dispatch = child.prepareRedirectedSimple(mem);
            *prepared = () {
                const beforeDispatch = mem.aliasExpansionStack.length;
                mem.aliasExpansionStack ~= aliases;
                scope (exit) mem.aliasExpansionStack.length = beforeDispatch;
                if (dispatch !is null) dispatch();
                else .executeProgram(expandedSource, mem, attributeScope_, multiline_, redirectionOwner_, false, &spliceSyntax_);
            };
        }
        while (current_.kind != TokenKind.eof && current_.offset < statementEnd) advance();
        return true;
    }


    /// ParseAndOr enters the reference word parser's ... mode for one command
    /// list. Keep the raw source and pass its lexical mode with deferred bodies.
    private bool tryMultiline(Memory mem) {
        if (current_.kind != TokenKind.ellipsis || !completeCommandWord(source_, current_)) return false;
        recordKeyword();
        auto start = current_.offset + current_.text.length;
        auto scanner = new CommandScanner(source_[start .. $], returnMode_, parserOptions_, true, false, 0,
            &spliceSyntax_, trackSyntaxCursor_ ? &scannedSyntax_ : null, start, documentPreview_, hereDocumentPolicy_);
        int depth;
        size_t end;
        bool content;
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof || (depth == 0 && token.kind == TokenKind.semicolon)) {
                if (depth) throw new ParseError("Unterminated multiline command");
                end = token.offset;
                break;
            }
            content = true;
            adjustDepth(depth, token);
        }
        if (!content) throw new ParseError("Expected a command after ...");
        auto fragment = source_[start .. start + end];
        if (retainSyntaxTree_) syntaxCommands_ ~= syntaxCommandList(parseSyntaxFragment(fragment, true));
        else if (historyTrail_ !is null) parseHistoryFragment(fragment, start, returnMode_, attributeScope_, true);
        else .parseProgram(fragment, returnMode_, parserOptions_, variableChecker_, attributeScope_, true, false,
                &spliceSyntax_, documentPreview_, hereDocumentPolicy_, null, null, null, sourceRewrite_, sourceTokenTape_);
        if (!syntaxOnly_) .executeProgram(fragment, mem, attributeScope_, true, null, false, &spliceSyntax_,
            false, hereDocumentPolicy_);
        moveTo(start + end);
        // The semicolon may sit on its own line in this mode.
        if (sourceTokenTape_ !is null && current_.kind == TokenKind.semicolon)
            sourceTokenTape_.token(source_[current_.offset .. current_.offset + 1], "Op_Semi");
        return true;
    }

    private bool tryExecuteAndOr(Memory mem, ref CommandScanner statement) {
        if (!pipelineStatementStart(current_.kind) && current_.kind != TokenKind.bang &&
                current_.kind != TokenKind.ifKeyword) return false;
        auto start = current_.offset;
        auto scanner = statementScannerAt(start, &statement);
        Token[] operators;
        int depth;
        size_t end;
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof) {
                if (depth != 0) throw new ParseError("Unterminated command delimiter");
                end = token.offset;
                break;
            }
            if (depth == 0 && isEndStatement(token.kind)) {
                end = token.offset;
                break;
            }
            if (depth == 0 && (token.kind == TokenKind.andIf || token.kind == TokenKind.orIf))
                operators ~= token;
            adjustDepth(depth, token);
        }
        if (operators.length == 0) return false;
        string[] clauses;
        size_t begin;
        foreach (op; operators) {
            clauses ~= commandFragment(start, begin, op.offset, scanner);
            begin = op.offset + op.text.length;
        }
        clauses ~= commandFragment(start, begin, end, scanner);
        SyntaxNode[] children;
        foreach (clause; clauses) {
            if (clause.length == 0) throw new YshError("expected command in &&/|| list");
            if (retainSyntaxTree_) children ~= syntaxCommandList(parseSyntaxFragment(clause));
            else parseProgram(clause);
        }
        if (retainSyntaxTree_) {
            SyntaxNode[] ops;
            foreach (op; operators)
                ops ~= SyntaxNode.token(op.kind == TokenKind.andIf ? "Op_DAmp" : "Op_DPipe", op.text);
            syntaxCommands_ ~= syntaxOperators("command.AndOr", children, ops);
        }
        if (!syntaxOnly_) {
            foreach (index, clause; clauses) {
                if (index > 0) {
                    auto previous = operators[index - 1].kind;
                    if (previous == TokenKind.andIf && mem.lastStatus != 0) continue;
                    if (previous == TokenKind.orIf && mem.lastStatus == 0) continue;
                }
                if (index + 1 < clauses.length) executeShellCondition(clause, mem);
                else executeProgram(clause, mem);
            }
        }
        consumeStatement();
        return true;
    }

    private void unexpectedRightParen(size_t offset, bool expectingCommand) {
        auto message = expectingCommand ? "Invalid word while parsing command" :
            inCommandList_ ? "Invalid word while parsing command list" :
            "Invalid word while parsing command line (Id.Op_RParen)";
        auto error = new ParseError(message);
        error.locate(source_, offset);
        throw error;
    }

    private bool tryExecuteAsync(Memory mem, ref CommandScanner statement) {
        if (current_.kind == TokenKind.rightParen)
            unexpectedRightParen(current_.offset, true);
        if (!pipelineStatementStart(current_.kind) && current_.kind != TokenKind.bang) return false;
        auto start = current_.offset;
        auto scanner = statementScannerAt(start, &statement);
        int depth;
        Token[] separators;
        bool timedStage;
        bool compoundList = current_.kind == TokenKind.bang;
        TokenKind previous;
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof || (depth == 0 &&
                    (token.kind == TokenKind.newline || token.kind == TokenKind.semicolon))) return false;
            if (depth == 0 && token.kind == TokenKind.amp) {
                if (needsRedirectPath(previous)) {
                    auto error = new ParseError("Invalid token after redirect operator");
                    error.locate(source_, start + token.offset);
                    throw error;
                }
                // In <&n and >&n, ampersand belongs to the redirection, not
                // the command-list grammar. Adjacency is significant.
                if (token.offset && (source_[start + token.offset - 1] == '<' ||
                        source_[start + token.offset - 1] == '>')) continue;
                if (parserOptions_ !is null && parserOptions_.get("no_parse_osh")) {
                    auto error = new ParseError("Use the 'fork' builtin instead of &");
                    error.locate(source_, start + token.offset, token.text.length);
                    throw error;
                }
                if (retainSyntaxTree_) {
                    auto child = syntaxCommandList(parseSyntaxFragment(commandFragment(start, 0, token.offset, scanner)));
                    syntaxCommands_ ~= syntaxSentence(child, "Op_Amp", token.text);
                    moveTo(start + token.offset + token.text.length);
                    return true;
                }
                string[] stages;
                size_t begin;
                if (!compoundList) foreach (separator; separators) {
                    stages ~= commandFragment(start, begin, separator.offset, scanner);
                    begin = separator.offset + separator.text.length;
                }
                stages ~= commandFragment(start, begin, token.offset, scanner);
                foreach (stage; stages) {
                    if (!stage.length) throw new ParseError("background job needs a command");
                    parseProgram(stage);
                }
                if (sourceTokenTape_ !is null)
                    sourceTokenTape_.token(source_[start + token.offset .. start + token.offset + 1], "Op_Amp");
                if (!syntaxOnly_) mem.lastStatus = runSourceJob(stages, mem,
                    (string stage, Memory child) { executeProgram(stage, child); return child.lastStatus; }, true);
                if (sourceRewrite_ !is null && scanner.documents().length)
                    movePastFragment(start, token.offset + 1, scanner);
                else moveTo(start + token.offset + 1);
                return true;
            }
            if (depth == 0 && token.timingPrefix) timedStage = true;
            if (depth == 0 && token.kind == TokenKind.rightParen)
                unexpectedRightParen(start + token.offset, isPipelineOperator(previous) ||
                    previous == TokenKind.andIf || previous == TokenKind.orIf || previous == TokenKind.bang);
            // Grease's background launcher uses stdout pipes and does not
            // consult the operator spellings rejected by the foreground path.
            if (depth == 0 && isPipelineOperator(token.kind) && !timedStage) separators ~= token;
            if (depth == 0 && (token.kind == TokenKind.andIf || token.kind == TokenKind.orIf)) compoundList = true;
            adjustDepth(depth, token);
            previous = token.kind;
        }
    }

    private void parseSubshell(Memory mem) {
        auto start = current_.offset;
        if (source_[start .. $].startsWith("((") && parserOptions_ !is null &&
                parserOptions_.get("no_parse_dparen")) {
            auto error = new ParseError("Bash (( not allowed in YSH (no_parse_dparen, see OILS-ERR-14 for wart)");
            error.locate(source_, start, 2);
            throw error;
        }
        if (auto arithmeticEnd = arithmeticCommandEnd(source_, start)) {
            auto arithmetic = parseShellArithmetic(source_[start + 2 .. arithmeticEnd - 2], parserOptions_);
            if (sourceTokenTape_ !is null) sourceTokenTape_.arithmeticCommand(source_[start .. arithmeticEnd], false);
            if (retainSyntaxTree_) {
                auto child = arithmetic.syntaxNode(&syntaxCapture);
                if (child !is null) syntaxCommands_ ~= SyntaxNode.record("command.DParen", [
                    SyntaxField("left", SyntaxNode.token("Op_DLeftParen", "((")),
                    SyntaxField("child", child),
                    SyntaxField("right", SyntaxNode.token("Op_DRightParen", ")")),
                ]);
            }
            moveTo(arithmeticEnd);
            if (!syntaxOnly_) {
                mem.traps.runDebug(mem);
                mem.trace.sourceCode(source_[start .. arithmeticEnd], mem);
                mem.lastStatus = arithmetic.evaluate(mem) != 0 ? 0 : 1;
            }
            return;
        }
        if (parserOptions_ !is null && parserOptions_.get("no_parse_osh")) {
            auto error = new ParseError("Subshell syntax ( ) isn't allowed in YSH (OILS-ERR-19)");
            error.locate(source_, start);
            throw error;
        }
        size_t end;
        auto body = collectParenthesizedCommand("subshell", end);
        if (!body.strip().length) throw new ParseError("subshell needs a command");
        if (sourceTokenTape_ !is null) {
            sourceTokenTape_.token(source_[start .. start + 1], "Op_LParen");
            sourceTokenTape_.token(source_[end - 1 .. end], "Right_Subshell");
        }
        if (sourceRewrite_ !is null) {
            sourceRewrite_.replace(source_, start, start + 1, "shell {");
            sourceRewrite_.replace(source_, end - 1, end, "}");
        }
        if (retainSyntaxTree_) {
            auto child = syntaxCommandList(parseSyntaxFragment(body));
            if (child !is null) syntaxCommands_ ~= SyntaxNode.record("command.Subshell", [
                SyntaxField("left", SyntaxNode.token("Op_LParen", "(")),
                SyntaxField("child", child),
                SyntaxField("right", SyntaxNode.token("Right_Subshell", ")")),
                SyntaxField("is_last_cmd", SyntaxNode.leaf("F")),
            ]);
        } else parseProgram(body);
        if (syntaxOnly_) return;
        mem.lastStatus = runSourceJob([body], mem,
            (string stage, Memory child) { executeProgram(stage, child); return child.lastStatus; }, false);
    }

    // Like '=', 'call' introduces an expression. Unlike '=', it enters
    // the command parser as a name. Its &, |, < and > are expression tokens.
    private bool startsCallExpression() const {
        return current_.kind == TokenKind.name && current_.text == "call" &&
            completeCommandWord(source_, current_);
    }

    private bool pipelineStatementStart(TokenKind kind) const {
        if (startsCallExpression()) return false;
        return kind == TokenKind.name || kind == TokenKind.leftParen || kind == TokenKind.leftBracket || kind == TokenKind.leftBrace || kind == TokenKind.ifKeyword ||
            kind == TokenKind.integer || kind == TokenKind.floating || kind == TokenKind.percent || kind == TokenKind.ellipsis ||
            isRedirectOperator(kind) || isProcessSubstitution(kind) ||
            kind == TokenKind.trueKeyword || kind == TokenKind.falseKeyword ||
            kind == TokenKind.colon ||
            kind == TokenKind.stringValue || kind == TokenKind.doubleQuoted || kind == TokenKind.backtickSubstitution ||
            kind == TokenKind.dollar || kind == TokenKind.slash || kind == TokenKind.tilde || kind == TokenKind.at ||
            kind == TokenKind.extendedGlobOpen ||
            kind == TokenKind.caseKeyword ||
            kind == TokenKind.whileKeyword ||
            kind == TokenKind.forKeyword;
    }

    private CommandScanner commandScannerAt(size_t start) {
        // Several commands can introduce here-documents on one header. A
        // scanner for a later command must start its body after earlier ones.
        size_t priorEnd;
        foreach (document; lexer_.hereDocuments.values)
            if (document.operatorOffset < start && document.bodyStart > start && document.endOffset > priorEnd)
                priorEnd = document.endOffset;
        auto scanner = new CommandScanner(source_[start .. $], returnMode_, parserOptions_, multiline_,
            suppressInitialTimeKeyword_, priorEnd > start ? priorEnd - start : 0, &spliceSyntax_,
            trackSyntaxCursor_ ? &scannedSyntax_ : null, start, documentPreview_, hereDocumentPolicy_,
            false, captureBoundaries_);
        if (historyTrail_ !is null && historyTrail_.completing) {
            scanner.completionTrail = historyTrail_;
            scanner.completionSourceOffset = historySourceOffset_ + start;
        }
        return scanner;
    }

    // The operator and redirect probes read the same statement before
    // executing anything. Share their tokens and the associated bodies.
    private CommandScanner statementScannerAt(size_t start, CommandScanner* statement) {
        if (statement is null || trackSyntaxCursor_ || documentPreview_ !is null)
            return commandScannerAt(start);
        if (*statement is null) *statement = commandScannerAt(start);
        assert((*statement).source.ptr == source_.ptr + start);
        (*statement).rewindStatement();
        return *statement;
    }

    private bool tryTime(Memory mem) {
        auto keywordEnd = suppressInitialTimeKeyword_ ? 0 : timeKeywordEnd(source_, current_);
        if (!keywordEnd) return false;
        recordKeyword();
        auto keyword = current_;
        // The reference consumes neither flags nor a following newline.
        while (current_.kind != TokenKind.eof && current_.offset < keywordEnd) advance();
        auto start = current_.offset;
        auto scanner = commandScannerAt(start);
        int depth;
        size_t end;
        while (true) {
            auto token = scanner.next();
            bool boundary = isEndStatement(token.kind) || token.kind == TokenKind.andIf ||
                token.kind == TokenKind.orIf || token.kind == TokenKind.rightParen || token.kind == TokenKind.rightBrace;
            if (token.kind == TokenKind.amp && !(token.offset &&
                    (source_[start + token.offset - 1] == '<' || source_[start + token.offset - 1] == '>')))
                boundary = true;
            if (token.kind == TokenKind.eof || (!depth && boundary)) {
                end = token.offset;
                break;
            }
            adjustDepth(depth, token);
        }
        auto pipeline = commandFragment(start, 0, end, scanner);
        if (!pipeline.length) throw new ParseError("time requires a pipeline");
        if (retainSyntaxTree_) {
            auto child = syntaxCommandList(parseSyntaxFragment(pipeline));
            if (child !is null) syntaxCommands_ ~= SyntaxNode.record("command.TimeBlock", [
                SyntaxField("keyword", SyntaxNode.token("KW_Time", source_[keyword.offset .. keywordEnd])),
                SyntaxField("pipeline", child),
            ]);
        } else if (sourceTokenTape_ !is null) parseNestedProgram(pipeline, attributeScope_, returnMode_);
        else parseProgram(pipeline);
        if (!syntaxOnly_) {
            import yshd.timing : snapshotTimes, reportTiming;
            auto before = snapshotTimes();
            mem.registerDerivedSource(pipeline, source_, start);
            // Re-enter in the current frame without tail exec permission:
            // accounting and reporting must run after an ordinary external.
            executeProgram(pipeline, mem);
            auto after = snapshotTimes();
            reportTiming(before, after, mem.descriptorFile(2));
        }
        if (!scanner.documents().length) moveTo(start + end);
        else while (current_.kind != TokenKind.eof && current_.offset < start + end) advance();
        return true;
    }

    private string commandFragment(size_t sourceStart, size_t begin, size_t end, CommandScanner scanner,
            size_t headerStart = size_t.max, SourceTokenTape tape = null) {
        import std.string : stripLeft;
        // The separator may follow an escaped space or a backslash-newline.
        // Trailing whitespace can belong to the command's last word.
        if (headerStart == size_t.max) headerStart = sourceStart + begin;
        auto header = stripLeft(source_[headerStart .. sourceStart + end]);
        auto fragment = header;
        auto offsets = scanner.documents().keys;
        sort(offsets);
        bool appended;
        foreach (offset; offsets) {
            if (offset < begin || offset >= end) continue;
            auto document = scanner.documents()[offset];
            // A nested document can already be inside the retained stage.
            if (document.unread || document.endOffset <= end) continue;
            if (!appended) { fragment ~= '\n'; appended = true; }
            fragment ~= source_[sourceStart + document.bodyStart .. sourceStart + document.endOffset];
        }
        if (tape is null) tape = sourceTokenTape_;
        if (((retainSyntaxTree_ && captureBoundaries_ !is null) || tape !is null || sourceRewrite_ !is null) && appended) {
            void recordSlice(string copy, string original, size_t offset) {
                if (tape !is null) tape.recordFragment(copy, original[offset .. offset + copy.length]);
                if (sourceRewrite_ !is null) sourceRewrite_.recordFragment(copy, original, offset);
                if (retainSyntaxTree_ && captureBoundaries_ !is null)
                    captureBoundaries_.registerSyntaxCopy(copy, original, offset);
            }
            recordSlice(fragment[0 .. header.length], header, 0);
            auto next = header.length + 1;
            foreach (offset; offsets) {
                if (offset < begin || offset >= end) continue;
                auto document = scanner.documents()[offset];
                if (document.unread || document.endOffset <= end) continue;
                const length = document.endOffset - document.bodyStart;
                recordSlice(fragment[next .. next + length], source_, sourceStart + document.bodyStart);
                next += length;
            }
        }
        return fragment;
    }

    private bool tryExecuteTopLevelPipeline(Memory mem, ref CommandScanner statement) {
        if (!pipelineStatementStart(current_.kind)) {
            return false;
        }

        auto statementStart = current_.offset;
        auto scanner = statementScannerAt(statementStart, &statement);
        int depth;
        Token[] separators;
        bool timedStage;
        size_t statementEnd = source_.length - statementStart;

        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof) {
                statementEnd = token.offset;
                break;
            }
            if (depth == 0 &&
                    (token.kind == TokenKind.newline ||
                     token.kind == TokenKind.semicolon)) {
                statementEnd = token.offset;
                break;
            }
            if (depth == 0 && token.timingPrefix) timedStage = true;
            if (depth == 0 && isPipelineOperator(token.kind)) {
                if (!timedStage) separators ~= token;
                continue;
            }
            adjustDepth(depth, token);
        }

        if (separators.length == 0) {
            return false;
        }

        string[] stages;
        size_t begin;
        foreach (separator; separators) {
            auto stage = commandFragment(statementStart, begin, separator.offset, scanner);
            if (stage.length == 0) throw new YshError("pipeline has an empty stage");
            stages ~= stage;
            begin = separator.offset + separator.text.length;
        }
        auto last = commandFragment(statementStart, begin, statementEnd, scanner);
        if (last.length == 0) throw new YshError("pipeline has an empty final stage");
        stages ~= last;

        if (syntaxOnly_) {
            SyntaxNode[] children;
            foreach (stage; stages) {
                if (retainSyntaxTree_) children ~= syntaxCommandList(parseSyntaxFragment(stage));
                else parseProgram(stage);
            }
            if (retainSyntaxTree_) {
                SyntaxNode[] ops;
                foreach (separator; separators)
                    ops ~= SyntaxNode.token(separator.kind == TokenKind.pipeAmp ? "Op_PipeAmp" : "Op_Pipe",
                        separator.text);
                syntaxCommands_ ~= syntaxOperators("command.Pipeline", children, ops);
            }
            consumeStatement();
            return true;
        }

        foreach (separator; separators) if (separator.kind == TokenKind.pipeAmp) {
            // The inherited evaluator accepts this syntax but raises before
            // running any stage, including opening its redirects.
            foreach (stage; stages) parseProgram(stage);
            rejectPipeAmp(separator, statementStart);
        }

        mem.lastArgument = "";
        mem.lastStatus = runSourcePipeline(stages, mem,
            (string stage, Memory stageMemory) {
                executeProgram(stage, stageMemory);
                return stageMemory.lastStatus;
            }, externalPipelineTail(last, mem));

        consumeStatement();
        return true;
    }

    // Only an independently running last stage can be suspended. In
    // particular, stopping the writer while a shell-owned read is blocked
    // on its pipe would also freeze the prompt. Inspect only the command
    // word here. Expansion and actual dispatch still belong to the parent.
    private bool externalPipelineTail(string source, Memory mem) {
        if (mem.jobs.terminal is null || mem.foregroundPipelineGroup || mem.traps.hasActions())
            return false;
        auto command = new ProgramParser(source, true, returnMode_, false, parserOptions_);
        if (command.current_.kind != TokenKind.name && command.current_.kind != TokenKind.slash)
            return false;
        auto parts = command.readCommandWord(null, true, WordUse.command);
        if (!command.lastWordStatic_ || parts.length != 1 || mem.resolvesHayNode(parts[0]))
            return false;
        auto choices = resolveCommand(parts[0], mem, false);
        return choices.length && choices[0].kind == "file";
    }

    private void rejectPipeAmp(Token separator, size_t start) {
        auto error = new FatalRuntimeError("fatal: |& isn't supported");
        error.locate(source_, start + separator.offset, separator.text.length);
        throw error;
    }

    private bool redirectableStatementStart(TokenKind kind) const {
        if (startsCallExpression()) return false;
        return kind == TokenKind.name || kind == TokenKind.leftParen || kind == TokenKind.leftBracket || kind == TokenKind.leftBrace ||
            kind == TokenKind.integer || kind == TokenKind.floating || kind == TokenKind.percent || kind == TokenKind.ellipsis ||
            isRedirectOperator(kind) || isProcessSubstitution(kind) || kind == TokenKind.extendedGlobOpen ||
            kind == TokenKind.trueKeyword || kind == TokenKind.falseKeyword ||
            kind == TokenKind.colon ||
            kind == TokenKind.stringValue || kind == TokenKind.doubleQuoted || kind == TokenKind.backtickSubstitution ||
            kind == TokenKind.dollar || kind == TokenKind.slash || kind == TokenKind.tilde || kind == TokenKind.at ||
            kind == TokenKind.caseKeyword ||
            kind == TokenKind.ifKeyword ||
            kind == TokenKind.whileKeyword ||
            kind == TokenKind.forKeyword ||
            kind == TokenKind.returnKeyword || kind == TokenKind.breakKeyword ||
            kind == TokenKind.continueKeyword;
    }

    private string decodeRedirectOperand(string raw, Memory mem, bool path) {
        auto pathParser = new ProgramParser(raw, false, ReturnMode.shell, false, parserOptions_, null, false, false, &spliceSyntax_);
        // Descriptor words and here strings undergo scalar expansion only.
        // A file named "10" must never turn >& 1* into an fd duplication.
        if (!path) {
            auto value = pathParser.readScalarWord(mem).text(false, parameterJoinSeparator(mem));
            if (pathParser.current_.kind != TokenKind.eof)
                throw new WordExpansionFailure("Expected a single redirect word");
            return value;
        }
        size_t end;
        if (pathParser.readBraceWordSyntax(end).present) throw new BraceRedirectError();
        auto parts = pathParser.readCommandWord(mem, false, WordUse.argument, false);
        if (parts.length != 1 || pathParser.current_.kind != TokenKind.eof) {
            throw new WordExpansionFailure("redirect path must expand to exactly one word");
        }
        return parts[0];
    }

    private string removedRedirect(size_t length) const {
        if (historyTrail_ is null && sourceTokenTape_ is null &&
                sourceRewrite_ is null && edits_ is null) return " ";
        // Keep subsequent word offsets when mapping back to the input.
        auto spaces = new char[length];
        spaces[] = ' ';
        return cast(string)spaces;
    }

    private bool atControlFlowCommand() {
        return current_.kind == TokenKind.returnKeyword || current_.kind == TokenKind.breakKeyword ||
            current_.kind == TokenKind.continueKeyword ||
            (current_.kind == TokenKind.name && current_.text == "exit" && completeCommandWord(source_, current_));
    }

    /// Only a simple command evaluates its argv and typed packet before its
    /// redirects. Compound bodies remain with their structural parser owner.
    private void delegate() prepareRedirectedSimple(Memory mem) {
        auto scanner = commandScannerAt(current_.offset);
        int depth;
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof) break;
            if (!depth && (isPipelineOperator(token.kind) || token.kind == TokenKind.andIf ||
                    token.kind == TokenKind.orIf || token.kind == TokenKind.amp ||
                    isRedirectOperator(token.kind))) return null;
            if (!depth && isEndStatement(token.kind)) {
                auto remaining = source_[current_.offset + token.offset .. $].strip();
                if (remaining.length && remaining != ";") return null;
            }
            adjustDepth(depth, token);
        }
        if (current_.kind == TokenKind.name && completeCommandWord(source_, current_)) {
            void delegate() aliasDispatch;
            if (tryExpandCommandAlias(mem, &aliasDispatch)) return aliasDispatch;
            ShellFunctionDefinition definition;
            auto functionParser = new ProgramParser(source_[current_.offset .. $], true,
                returnMode_, false, parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_, true,
                ParameterWordMode.none, false, null, hereDocumentPolicy_);
            if (functionParser.scanShellFunction(definition)) return null;
            auto retained = new ProgramParser(source_[current_.offset .. $], true,
                returnMode_, false, parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_, true,
                ParameterWordMode.none, false, null, hereDocumentPolicy_);
            if (retained.tryRetainedAssignment(null)) return null;
            if (retainedAssertSyntax()) return null;
            switch (current_.text) {
            case "json": case "json8":
                if (mem.pureEvaluation || mem.runningHay) return null;
                mem.traps.runDebug(mem);
                return prepareJson(mem);
            case "pp":
                if (mem.pureEvaluation || mem.runningHay) return null;
                mem.traps.runDebug(mem);
                return preparePrettyPrint(mem);
            case "⟦": case "until": case "declare": case "typeset": case "local": case "typed":
            case "try": case "error": case "failed": case "call":
                return null;
            default: break;
            }
        } else if (current_.kind == TokenKind.leftBracket) {
            if (current_.offset + 1 < source_.length && source_[current_.offset + 1] == '[') return null;
        } else if (current_.kind != TokenKind.trueKeyword && current_.kind != TokenKind.falseKeyword &&
                current_.kind != TokenKind.colon && current_.kind != TokenKind.at &&
                !isCommandWordToken(current_.kind)) return null;
        if (current_.kind == TokenKind.leftBrace || current_.kind == TokenKind.leftParen ||
                current_.kind == TokenKind.ifKeyword || current_.kind == TokenKind.caseKeyword ||
                current_.kind == TokenKind.whileKeyword || current_.kind == TokenKind.forKeyword ||
                current_.kind == TokenKind.returnKeyword || current_.kind == TokenKind.breakKeyword ||
                current_.kind == TokenKind.continueKeyword) return null;
        mem.traps.runDebug(mem);
        return prepareCommandInvocation(mem);
    }

    private bool tryExecuteTopLevelRedirect(Memory mem, string* redirectedCommand = null,
            bool commandSubstitution = false, CommandScanner* statement = null) {
        redirectStatusChecked_ = false;
        if (!redirectableStatementStart(current_.kind)) {
            return false;
        }

        auto statementStart = current_.offset;
        auto scanner = statementScannerAt(statementStart, statement);
        int depth;
        size_t statementEnd = source_.length - statementStart;
        TokenKind terminator;
        Token[] tokens;
        bool compound = current_.kind == TokenKind.ifKeyword || current_.kind == TokenKind.caseKeyword;
        bool suffixReady = compound;
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof) {
                statementEnd = token.offset;
                terminator = token.kind;
                break;
            }
            if (depth == 0 &&
                    (token.kind == TokenKind.newline ||
                     token.kind == TokenKind.semicolon)) {
                statementEnd = token.offset;
                terminator = token.kind;
                break;
            }

            if (depth == 0 && compound &&
                    (token.kind == TokenKind.elseKeyword || token.kind == TokenKind.elifKeyword))
                suffixReady = false;
            if (depth == 0 && (!compound || suffixReady)) tokens ~= token;
            adjustDepth(depth, token);
            if (compound && depth == 0 && token.kind == TokenKind.rightBrace) suffixReady = true;
        }
        struct Redirection {
            int descriptor;
            TokenKind kind;
            bool duplicate;
            string operand;
            bool hereDocument;
            bool expandHereDocument;
            bool omitHereStringNewline;
            string descriptorVariable;
            size_t operatorOffset;
            size_t operandOffset;
            size_t operandLength;
            int sourceDescriptor;
            bool moveDescriptor;
        }
        Redirection[] redirects;
        FieldSpan[] redirectFields;
        SyntaxNode[] redirectSyntax;
        bool leadingRedirect;
        string commandSource;
        SourceGap[] sourceGaps;
        const strictControlRedirects = parserOptions_ !is null && parserOptions_.get("no_parse_ignored");
        size_t copiedThrough;
        HereDocument[] rewriteDocuments;
        void removeRedirect(size_t start, size_t end) {
            auto replacement = removedRedirect(end - start);
            if ((!syntaxOnly_ || strictControlRedirects || retainSyntaxTree_) && replacement.length < end - start)
                sourceGaps ~= SourceGap(commandSource.length, end - start - replacement.length);
            commandSource ~= replacement;
        }
        const statementSource = source_[statementStart .. $];
        foreach (index, token; tokens) {
            if (token.offset < copiedThrough) continue;
            auto kind = token.kind;
            if (!isRedirectOperator(kind)) continue;
            auto begin = token.offset;
            const bothOutputs = redirectsBothOutputs(kind);
            int descriptor = kind == TokenKind.less || kind == TokenKind.lessGreater ||
                kind == TokenKind.tripleLess || kind == TokenKind.shiftLeft ? 0 : 1;
            string descriptorVariable;
            size_t prefixLength;
            if (!bothOutputs && index > 0) {
                const number = tokens[index - 1];
                // Grease's Lit_Number is one or two decimal digits.
                if (number.kind == TokenKind.integer && number.startsShellWord && number.text.length <= 2 &&
                        touchesRedirect(statementSource, number.offset + number.text.length, begin)) {
                    begin = number.offset;
                    prefixLength = number.text.length;
                    descriptor = to!int(number.text);
                }
            }
            if (!prefixLength && !bothOutputs && index >= 3) {
                const opening = tokens[index - 3];
                const name = tokens[index - 2];
                const closing = tokens[index - 1];
                if (opening.startsShellWord && opening.text == "{" && closing.text == "}" &&
                        opening.offset + 1 == name.offset && name.offset + name.text.length == closing.offset &&
                        touchesRedirect(statementSource, closing.offset + 1, begin) &&
                        name.text.length && asciiIdentifierStart(name.text[0])) {
                    bool identifier = true;
                    foreach (ch; name.text) if (!asciiIdentifierContinue(ch)) identifier = false;
                    if (identifier) {
                        begin = opening.offset;
                        prefixLength = closing.offset + 1 - begin;
                        descriptorVariable = name.text;
                    }
                }
            }
            if (begin < copiedThrough) {
                auto error = new ParseError("Invalid token after redirect operator");
                error.locate(source_, statementStart + begin, prefixLength);
                throw error;
            }
            if (begin == 0) leadingRedirect = true;
            if (kind == TokenKind.shiftLeft) {
                auto document = token.offset in scanner.documents();
                if (document is null) throw new ParseError("expected here document");
                if (sourceRewrite_ !is null) rewriteDocuments ~= *document;
                commandSource ~= source_[statementStart + copiedThrough .. statementStart + begin];
                removeRedirect(begin, document.wordEnd);
                copiedThrough = document.wordEnd;
                if (syntaxOnly_ && !document.quoted) {
                    // For an unstripped document, retain source identity
                    // through nested captures so diagnostics use the outer
                    // input's label, column and line number.
                    auto body = document.stripTabs ? document.body :
                        statementSource[document.bodyStart .. document.bodyStart + document.body.length];
                    try { evaluateDoubleQuoted(body, null, QuoteContext.hereDocument); }
                    catch (YshError error) {
                        if (trackSyntaxCursor_ && terminator == TokenKind.newline)
                            scannedSyntax_ = SyntaxCursor(statementStart + document.endOffset, true);
                        throw error;
                    }
                }
                if (retainSyntaxTree_ || sourceTokenTape_ !is null) {
                    const spelling = document.stripTabs ? "<<-" : "<<";
                    if (sourceTokenTape_ !is null) {
                        if (prefixLength)
                            sourceTokenTape_.token(statementSource[begin .. begin + prefixLength],
                                descriptorVariable.length ? "Lit_RedirVarName" : "Lit_Number");
                        sourceTokenTape_.token(statementSource[token.offset .. token.offset + spelling.length],
                            redirectTokenId(spelling));
                    }
                    auto argument = syntaxHereRedirectArgument(statementSource, token.offset + spelling.length,
                        *document);
                    if (retainSyntaxTree_) redirectSyntax ~= syntaxRedirect(spelling, descriptor, descriptorVariable, argument);
                }
                redirects ~= Redirection(descriptor, kind, false, document.body, true, !document.quoted,
                    false, descriptorVariable, statementStart + token.offset);
                continue;
            }
            auto operandStart = token.offset + token.text.length;
            // Keep the following source available to the command lexer: its
            // lookahead may encounter a later here-document on this header.
            auto operandParser = new ProgramParser(source_[statementStart + operandStart .. $], true, returnMode_,
                false, parserOptions_, null, false, multiline_, &spliceSyntax_, true, ParameterWordMode.none,
                false, documentPreview_, hereDocumentPolicy_, retainSyntaxTree_ ? captureBoundaries_ : null);
            const fileOnly = needsRedirectPath(kind);
            bool duplicate = !fileOnly && kind != TokenKind.clobber && operandParser.current_.kind == TokenKind.amp;
            const joinedDuplicate = duplicate && operandParser.current_.offset == 0;
            if (duplicate) operandParser.advance();
            auto rawStart = operandStart + operandParser.current_.offset;
            const operandLength = duplicate
                ? debugWordLength(operandParser.source_, operandParser.current_) : 0;
            const operandKind = operandParser.current_.kind;
            if (isEndStatement(operandKind) ||
                    (fileOnly && (operandKind == TokenKind.amp || isRedirectOperator(operandKind)))) {
                auto error = new ParseError("Invalid token after redirect operator");
                const length = isEndStatement(operandKind) ? 1 : operandParser.current_.text.length;
                error.locate(source_, statementStart + rawStart, length);
                throw error;
            }
            size_t wordEnd;
            auto trackCompletion = historyTrail_ !is null && historyTrail_.completing;
            BraceWordPart[] operandParts;
            auto parts = operandParser.readCommandWord(null, false, WordUse.argument, true,
                trackCompletion || sourceTokenTape_ !is null || edits_ !is null ? &wordEnd : null,
                retainSyntaxTree_ || sourceTokenTape_ !is null ? &operandParts : null);
            if (parts.length != 1) throw new YshError("redirect requires exactly one operand");
            if (edits_ !is null && !duplicate) {
                const base = edits_.offset(statementSource);
                if (base != size_t.max)
                    redirectFields ~= FieldSpan("redirect", base + begin, base + rawStart,
                        base + operandStart + wordEnd);
            }
            if (sourceTokenTape_ !is null) {
                if (prefixLength)
                    sourceTokenTape_.token(statementSource[begin .. begin + prefixLength],
                        descriptorVariable.length ? "Lit_RedirVarName" : "Lit_Number");
                auto spelling = statementSource[token.offset .. operandStart + joinedDuplicate];
                sourceTokenTape_.token(spelling, duplicate && !joinedDuplicate ? null : redirectTokenId(spelling));
                sourceTokenTape_.word(statementSource[rawStart .. operandStart + wordEnd], operandParts);
            }
            if (retainSyntaxTree_) {
                auto argument = duplicate && !joinedDuplicate ? null : syntaxWord(operandParts, &operandParser.syntaxCapture);
                if (argument !is null && kind == TokenKind.tripleLess)
                    argument = SyntaxNode.record("redir_param.HereWord", [
                        SyntaxField("w", argument),
                        SyntaxField("is_multiline", SyntaxNode.leaf(operandParser.lastWordTriple_ ? "T" : "F")),
                    ]);
                redirectSyntax ~= syntaxRedirect(joinedDuplicate ? token.text ~ "&" : token.text,
                    descriptor, descriptorVariable, argument);
            }
            auto end = operandStart + operandParser.current_.offset;
            if (trackCompletion && !duplicate && kind != TokenKind.tripleLess) {
                historyTrail_.redirectPath = historyWordSpan(statementStart + rawStart,
                    statementStart + operandStart + wordEnd);
            }
            commandSource ~= source_[statementStart + copiedThrough .. statementStart + begin];
            removeRedirect(begin, end);
            copiedThrough = end;
            redirects ~= Redirection(descriptor, kind, duplicate,
                source_[statementStart + rawStart .. statementStart + copiedThrough], false, false,
                kind == TokenKind.tripleLess && operandParser.lastWordTriple_, descriptorVariable,
                statementStart + token.offset, statementStart + rawStart, operandLength);
        }
        if (redirects.length == 0) return false;
        commandSource ~= source_[statementStart + copiedThrough .. statementStart + statementEnd];
        if (sourceRewrite_ !is null) {
            // Command words are visited before redirects, including any
            // words that follow an operand in the original header.
            if (commandSource.strip().length) {
                sourceRewrite_.pushMask(commandSource, source_, statementStart);
                scope (exit) sourceRewrite_.popMask();
                parseProgram(commandSource);
            }
            auto at = sourceRewrite_.cursorThrough(source_, statementStart + statementEnd);
            auto first = redirects[0].operatorOffset;
            if (rewriteDocuments.length) {
                // DoRedirect calls PrintUntil on *every* operator. After
                // emitting a document, its cursor is past the terminator.
                // An ordinary redirect rewinds to its operator (not the
                // preceding fd) and later visits copy those bytes again.
                import std.array : appender;
                auto output = appender!string;
                auto start = first > at ? first : at;
                at = start;
                size_t i;
                foreach (redirect; redirects) {
                    auto op = redirect.operatorOffset;
                    if (at < op) output.put(source_[at .. op]);
                    at = op;
                    if (!redirect.hereDocument) continue;
                    auto document = rewriteDocuments[i++];
                    output.put(rewriteHereDocument(statementStart, document));
                    at = statementStart + document.endOffset;
                }
                sourceRewrite_.documents(source_, start, at, output.data);
            } else sourceRewrite_.ordinaryRedirects(source_, first, redirects[$ - 1].operatorOffset, at);
            consumeStatement();
            return true;
        }
        if (strictControlRedirects) {
            auto command = new ProgramParser(commandSource, true, returnMode_, false,
                parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
            if (command.atControlFlowCommand()) {
                auto keyword = command.current_;
                auto offset = statementStart + keyword.offset;
                foreach (gap; sourceGaps) {
                    if (gap.offset >= keyword.offset) break;
                    offset += gap.removed;
                }
                auto error = new ParseError("Control flow shouldn't have redirects");
                error.locate(source_, offset, keyword.text.length);
                throw error;
            }
        }
        if (redirectedCommand !is null) *redirectedCommand = commandSource;

        if (syntaxOnly_) {
            if (retainSyntaxTree_) {
                SyntaxNode child;
                if (strip(commandSource).length) {
                    SyntaxNode[] children;
                    if (captureBoundaries_ !is null)
                        captureBoundaries_.registerSyntaxCopy(commandSource, source_, statementStart, sourceGaps);
                    .parseProgram(commandSource, returnMode_, parserOptions_, variableChecker_, attributeScope_, multiline_,
                        leadingRedirect, &spliceSyntax_, documentPreview_, hereDocumentPolicy_, captureBoundaries_, &children);
                    if (children.length == 1) child = children[0];
                } else child = SyntaxNode.group("command.NoOp", []);
                // In the permissive OSH grammar these redirects are parsed
                // but discarded from the control-flow node.
                auto tree = child !is null && child.label == "command.ControlFlow"
                    ? child : syntaxRedirectedCommand(child, redirectSyntax);
                if (tree !is null) syntaxCommands_ ~= tree;
            } else if (strip(commandSource).length) {
                if (historyTrail_ !is null) parseHistoryFragment(commandSource, statementStart, returnMode_,
                    attributeScope_, multiline_, leadingRedirect);
                else {
                    if (sourceTokenTape_ !is null)
                        sourceTokenTape_.pushMaskedSource(commandSource, statementSource[0 .. statementEnd]);
                    scope (exit) if (sourceTokenTape_ !is null) sourceTokenTape_.popMaskedSource();
                    const prior = edits_ is null ? 0 : edits_.sites.length;
                    if (edits_ !is null) edits_.mask(commandSource, statementSource[0 .. statementEnd]);
                    .parseProgram(commandSource, returnMode_, parserOptions_, variableChecker_, attributeScope_, multiline_,
                        leadingRedirect, &spliceSyntax_, documentPreview_, hereDocumentPolicy_,
                        edits_ is null ? null : captureBoundaries_, null, null,
                        null, sourceTokenTape_);
                    if (edits_ !is null && prior < edits_.sites.length && !compound) {
                        auto owner = edits_.sites[prior];
                        if (owner.command) foreach (field; redirectFields)
                            owner.add(field.kind, field.label, field.start, field.end);
                    }
                }
            }
            consumeStatement();
            return true;
        }

        auto hasCommand = commandSource.strip().length != 0;
        bool captureInput;
        // In a command substitution, a lone < redirect of NoOp invokes
        // builtin cat. A semicolon forms a Sentence even at end of input.
        if (commandSubstitution && !hasCommand && redirects.length == 1 &&
                redirects[0].kind == TokenKind.less && !redirects[0].duplicate &&
                !redirects[0].descriptorVariable.length) {
            while (terminator == TokenKind.newline) terminator = scanner.next().kind;
            captureInput = terminator == TokenKind.eof;
        }

        auto frame = new DescriptorScope(mem);
        HereInputWriter[] hereInputWriters;
        string restoreIssue;
        string applyIssue;
        size_t lastMoveOffset;
        bool appliedRedirects;
        scope (success) mem.jobs.reapDeferredHereInputs(mem);
        scope (success) if (appliedRedirects && restoreIssue.length) {
            auto error = new FatalRuntimeError("fatal: Fatal error popping redirect: Bad file descriptor");
            error.locate(source_, lastMoveOffset, 2);
            throw error;
        }
        scope (exit) {
            restoreIssue = frame.finish();
            if (restoreIssue.length) mem.diagnostic(restoreIssue);
            if (applyIssue.length) mem.diagnostic(applyIssue);
            finishHereInputs(hereInputWriters, mem);
        }
        auto command = new ProgramParser(commandSource, false, returnMode_, false,
            parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
        command.visibleAliases_ = visibleAliases_.dup;
        command.redirectionOwner_ = frame;
        if (command.atControlFlowCommand()) {
            // OSH accepts these redirects but drops them without expansion.
            executeProgram(commandSource, mem);
            redirectStatusChecked_ = true;
            consumeStatement();
            return true;
        }
        mem.registerDerivedSource(commandSource, source_, statementStart, sourceGaps);
        void delegate() dispatch;
        try { dispatch = hasCommand ? command.prepareRedirectedSimple(mem) : null; }
        catch (WordExpansionFailure error) {
            failWordExpansion(mem, error);
            return true;
        }
        // Evaluation precedes all descriptor changes, including here-document
        // expansion. A failed eager argument therefore creates no files.
        foreach (ref redirect; redirects) {
            try {
                if (redirect.hereDocument) {
                    if (redirect.expandHereDocument)
                        redirect.operand = evaluateDoubleQuoted(redirect.operand, mem, QuoteContext.hereDocument);
                    redirect.expandHereDocument = false;
                } else {
                    redirect.operand = decodeRedirectOperand(redirect.operand, mem,
                        !redirect.duplicate && redirect.kind != TokenKind.tripleLess);
                    if (redirect.duplicate && redirect.operand != "-") {
                        redirect.moveDescriptor = redirect.operand.endsWith("-");
                        auto descriptor = redirect.moveDescriptor
                            ? redirect.operand[0 .. $ - 1] : redirect.operand;
                        try { redirect.sourceDescriptor = to!int(descriptor.strip()); }
                        catch (ConvException error) {
                            import yshd.traps : shellQuote;
                            auto message = redirect.operand.length
                                ? "Invalid descriptor " ~ shellQuote(redirect.operand) ~
                                    ".  Expected D, -, or D- where D is an integer"
                                : "Redirect descriptor can't be empty";
                            auto location = mem.sourcePosition(source_, redirect.operandOffset,
                                redirect.operandLength);
                            mem.diagnostic(formatSourceDiagnostic(location, message));
                            mem.lastStatus = 1;
                            consumeStatement();
                            return true;
                        }
                        if (redirect.moveDescriptor && !mem.pureEvaluation) frame.useOrderedRestores();
                    }
                }
            } catch (BraceRedirectError error) {
                mem.diagnostic(error.msg);
                mem.lastStatus = 1;
                consumeStatement();
                return true;
            } catch (WordExpansionFailure error) {
                failWordExpansion(mem, error);
                return true;
            }
        }
        // PureExecutor evaluates redirect operands, but leaves the live
        // descriptor table and filesystem untouched.
        if (!mem.pureEvaluation) foreach (redirect; redirects) {
            if (redirect.descriptorVariable.length && redirect.duplicate && redirect.operand == "-") {
                auto cell = mem.getShellCell(redirect.descriptorVariable);
                if (cell is null || cell.value.kind != ValueKind.stringValue) continue;
                try redirect.descriptor = to!int(cell.value.stringValue.strip());
                catch (Exception error) { continue; }
                if (redirect.descriptor < 0) continue;
                redirect.descriptorVariable = "";
            }
            if (redirect.duplicate && redirect.moveDescriptor && !redirect.descriptorVariable.length &&
                    redirect.descriptor == redirect.sourceDescriptor) continue;
            if (!redirect.descriptorVariable.length && !redirect.moveDescriptor)
                frame.save(redirect.descriptor);
            import core.sys.posix.sys.resource : rlimit, getrlimit, RLIMIT_NOFILE;
            rlimit limit;
            if (!(redirect.duplicate && redirect.operand == "-") &&
                    (getrlimit(RLIMIT_NOFILE, &limit) < 0 ||
                     cast(ulong)redirect.descriptor >= limit.rlim_cur)) {
                mem.errorFile.writeln("ysh-d: file descriptor out of range: ", redirect.descriptor);
                mem.lastStatus = 1;
                consumeStatement();
                return true;
            }
            File selected;
            HereInputWriter hereInputWriter;
            if (redirect.duplicate) {
                // Snapshot the selected stream now, preserving left-to-right
                // behavior of >file 2>&1 versus 2>&1 >file.
                if (redirect.operand == "-") {
                    mem.bindDescriptor(redirect.descriptor, File.init);
                    continue;
                }
                auto sourceFd = redirect.sourceDescriptor;
                import core.stdc.errno : errno, EBADF;
                int descriptorError = EBADF;
                if ((sourceFd >= 0 && sourceFd <= 2) || mem.hasExtraDescriptor(sourceFd)) {
                    selected = mem.descriptorFile(sourceFd);
                } else {
                    import core.sys.posix.fcntl : fcntl, F_GETFL, O_ACCMODE, O_RDONLY, O_WRONLY;
                    import core.sys.posix.unistd : dup, close;
                    auto physicalFd = mem.physicalDescriptor(sourceFd);
                    auto flags = fcntl(physicalFd, F_GETFL);
                    auto copy = flags < 0 ? -1 : dup(physicalFd);
                    if (copy < 0) {
                        descriptorError = errno;
                    } else {
                        try {
                            selected.fdopen(copy, (flags & O_ACCMODE) == O_RDONLY ? "r" :
                                (flags & O_ACCMODE) == O_WRONLY ? "w" : "r+");
                        } catch (ErrnoException error) {
                            close(copy);
                            mem.errorFile.writeln("ysh-d: ", error.msg);
                            mem.lastStatus = 1;
                            consumeStatement();
                            return true;
                        }
                    }
                }
                if (!selected.isOpen) {
                    import core.stdc.string : strerror;
                    auto detail = to!string(strerror(descriptorError));
                    mem.diagnostic(format("F_GETFD fd %s: %s", sourceFd, detail));
                    auto position = mem.sourcePosition(source_, redirect.operatorOffset, 2);
                    applyIssue = formatSourcePrefix(position) ~ "I/O error applying redirect: " ~ detail;
                    mem.lastStatus = 1;
                    consumeStatement();
                    return true;
                }
            } else {
                try {
                    if (redirect.kind == TokenKind.tripleLess || redirect.hereDocument) {
                        auto body = redirect.operand;
                        if (!redirect.hereDocument && !redirect.omitHereStringNewline) body ~= "\n";
                        selected = openHereInput(body, mem, hereInputWriter);
                        if (hereInputWriter.child !is null) hereInputWriters ~= hereInputWriter;
                    } else {
                        if ((redirect.kind == TokenKind.greater || redirect.kind == TokenKind.ampGreater) &&
                                mem.options.get("noclobber"))
                            selected = openNoclobberOutput(redirect.operand);
                        else if (redirect.kind == TokenKind.lessGreater)
                            selected = openReadWriteRedirect(redirect.operand);
                        else selected = File(redirect.operand, redirect.kind == TokenKind.less
                                ? "r" : redirect.kind == TokenKind.shiftRight ||
                                    redirect.kind == TokenKind.ampShiftRight ? "a" : "w");
                    }
                } catch (ErrnoException error) {
                    mem.errorFile.writeln("ysh-d: ", error.msg);
                    mem.lastStatus = 1;
                    consumeStatement();
                    return true;
                }
            }
            const named = redirect.descriptorVariable.length != 0;
            auto destination = redirect.descriptor;
            if (named) {
                import yshd.process : bindNamedDescriptor;
                try destination = bindNamedDescriptor(selected, redirect.descriptorVariable, mem);
                catch (ErrnoException error) {
                    mem.diagnostic("ysh-d: " ~ error.msg);
                    mem.lastStatus = 1;
                    consumeStatement();
                    return true;
                }
            } else {
                if (redirect.moveDescriptor) frame.save(destination, true);
                mem.bindDescriptor(destination, selected);
            }
            if (redirect.moveDescriptor) {
                frame.moveFrom(redirect.sourceDescriptor, destination, named);
                lastMoveOffset = redirect.operatorOffset;
            }
            if (redirectsBothOutputs(redirect.kind)) {
                frame.save(2);
                mem.bindDescriptor(2, selected);
            }
            if (hereInputWriter.child !is null)
                mem.trace.processStart(hereInputWriter.child.pid, TraceProcessKind.hereDoc, [], mem);
        }
        appliedRedirects = true;
        if (hasCommand) {
            if (dispatch !is null) {
                dispatch();
                if (!mem.processSubstitutions.hasChildren()) checkErrexit(mem);
            } else .executeProgram(commandSource, mem, attributeScope_, multiline_, frame, leadingRedirect, &spliceSyntax_,
                false, hereDocumentPolicy_);
            // A process-substitution consumer must receive EOF after this
            // frame restores the command's redirected descriptors.
            redirectStatusChecked_ = !mem.processSubstitutions.hasChildren();
        } else if (captureInput) {
            import yshd.private_builtins : runPrivateBuiltin;
            mem.lastStatus = runPrivateBuiltin("cat", [], mem);
        } else mem.lastStatus = 0;
        auto output = mem.descriptorFile(1);
        auto errors = mem.descriptorFile(2);
        if (output.isOpen) output.flush();
        if (errors.isOpen) errors.flush();

        consumeStatement();
        return true;
    }

    private SyntaxNode syntaxHereRedirectArgument(string source, size_t wordStart, const HereDocument document) {
        auto parser = new ProgramParser(source[wordStart .. document.wordEnd], true, returnMode_, false,
            parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
        BraceWordPart[] parts;
        parser.readCommandWord(null, false, WordUse.argument, true, null, &parts);
        if (sourceTokenTape_ !is null) {
            if (!parts.length) sourceTokenTape_.token(source[wordStart .. document.wordEnd], null);
            else sourceTokenTape_.word(source[wordStart + parts[0].token.offset .. document.wordEnd], parts);
            sourceTokenTape_.hereDocument(source[document.bodyStart .. document.endOffset],
                document.quoted, document.stripTabs, document.body);
            if (!retainSyntaxTree_) return null;
        }
        auto delimiter = syntaxWord(parts, null, SyntaxTilde.literal);
        const strictBackslash = parserOptions_ !is null && parserOptions_.get("no_parse_backslash");
        if (captureBoundaries_ !is null) {
            size_t original = document.bodyStart;
            size_t copied;
            while (copied < document.body.length) {
                if (document.stripTabs) while (source[original] == '\t') ++original;
                const newline = document.body[copied .. $].indexOf('\n');
                const length = newline < 0 ? document.body.length - copied : cast(size_t)newline + 1;
                captureBoundaries_.registerSyntaxCopy(document.body[copied .. copied + length], source, original);
                copied += length;
                original += length;
            }
        }
        auto input = syntaxHereDocumentInput(document.body, document.quoted, strictBackslash, &syntaxCapture);
        if (delimiter is null || input is null) return null;

        auto fields = [SyntaxField("here_begin", delimiter)];
        if (document.endOffset > document.bodyStart) {
            auto consumed = source[document.bodyStart .. document.endOffset];
            const contentEnd = consumed.length - (consumed[$ - 1] == '\n');
            const lastLine = consumed[0 .. contentEnd].lastIndexOf('\n');
            auto terminator = consumed[cast(size_t)(lastLine + 1) .. $];
            while (document.stripTabs && terminator.startsWith("\t")) terminator = terminator[1 .. $];
            fields ~= SyntaxField("here_end_tok", SyntaxNode.token("Undefined_Tok", terminator));
        }
        fields ~= SyntaxField("stdin_parts", input);
        return SyntaxNode.record("redir_param.HereDoc", fields);
    }

    private static string redirectTokenId(string spelling) {
        switch (spelling) {
        case "<": return "Redir_Less";
        case ">": return "Redir_Great";
        case "<<": return "Redir_DLess";
        case "<<-": return "Redir_DLessDash";
        case "<<<": return "Redir_TLess";
        case ">>": return "Redir_DGreat";
        case ">&": return "Redir_GreatAnd";
        case "<&": return "Redir_LessAnd";
        case "<>": return "Redir_LessGreat";
        case ">|": return "Redir_Clobber";
        case "&>": return "Redir_AndGreat";
        case "&>>": return "Redir_AndDGreat";
        default: return null;
        }
    }

    private static SyntaxNode syntaxRedirect(string spelling, int descriptor, string variable, SyntaxNode argument) {
        auto id = redirectTokenId(spelling);
        if (argument is null || id is null) return null;
        auto location = variable.length
            ? SyntaxNode.record("redir_loc.VarName", [SyntaxField("name", SyntaxNode.leaf(variable))])
            : SyntaxNode.record("redir_loc.Fd", [SyntaxField("fd", SyntaxNode.leaf(to!string(descriptor)))]);
        return SyntaxNode.record("Redir", [
            SyntaxField("op", SyntaxNode.token(id, spelling)),
            SyntaxField("loc", location),
            SyntaxField("arg", argument),
        ]);
    }

    private string rewriteHereDocument(size_t statementStart, HereDocument document) {
        auto documentEnd = statementStart + document.endOffset;
        auto bodyStart = statementStart + document.bodyStart;
        auto wordEnd = statementStart + document.wordEnd;
        auto delimiter = documentEnd;
        if (delimiter > bodyStart && source_[delimiter - 1] == '\n') --delimiter;
        while (delimiter > bodyStart && source_[delimiter - 1] != '\n') --delimiter;
        auto quotes = document.quoted ? "'''" : "\"\"\"";
        auto body = source_[bodyStart .. delimiter];
        QuotedRewritePart[] parts;
        if (!document.quoted)
            evaluateDoubleQuoted(body, null, QuoteContext.hereDocument, null, &parts);
        if (!body.length || !document.quoted && !sourceRewrite_.trimHereDocument(body, parts, document.stripTabs))
            return "<<< " ~ quotes ~ quotes ~ "\n";
        // The first visited part prints the original bytes between the
        // delimiter word and body, even across other pipeline stages.
        auto header = sourceRewrite_.originalSpan(source_, wordEnd, bodyStart);
        if (!document.quoted)
            body = sourceRewrite_.rewriteInterior(body, parts,
                (string capture) { return rewriteShellSource(capture, parserOptions_, true); }, true);
        return "<<< " ~ quotes ~ header ~ body ~ quotes ~ "\n";
    }

    private void consumeStatement() {
        auto start = current_.offset;
        auto scanner = commandScannerAt(start);
        int depth;
        size_t end;
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof || (depth == 0 && isEndStatement(token.kind))) {
                end = start + token.offset;
                break;
            }
            adjustDepth(depth, token);
        }
        if (scanner.documents().length == 0) moveTo(end);
        else while (current_.kind != TokenKind.eof && current_.offset < end) {
            // Register redirects on the main lexer without letting an
            // arithmetic newline drain its pending documents.
            auto offset = current_.offset;
            if (current_.kind == TokenKind.dollar && end - offset >= 3 && source_[offset .. offset + 3] == "$((")
                lexer_.skipScalarExpansion(shellArithmeticEnd(source_, offset + 1));
            advance();
        }
    }

    private void parseDeclaration(Memory mem, bool readOnly) {
        const keyword = current_;
        advance(); // var / const
        scope (success) if (sourceTokenTape_ !is null)
            sourceTokenTape_.expressionCommand(source_[keyword.offset .. current_.offset],
                keyword.text, readOnly ? "KW_Const" : "KW_Var");

        string[] names;
        bool untyped = true;
        scope (success) if (edits_ !is null)
            foreach (name; names) edits_.shadow(source_, current_.offset, name);
        while (true) {
            if (current_.kind != TokenKind.name) {
                throw new ParseError(format(
                    "expected variable name at byte %s", current_.offset));
            }
            names ~= current_.text;
            variableChecker_.declare(current_.text, readOnly);
            advance();

            if (current_.kind == TokenKind.colon) { untyped = false; advance(); }
            if (current_.kind == TokenKind.name) { untyped = false; parseTypeExpression(); }

            if (current_.kind != TokenKind.comma) {
                break;
            }
            advance();
        }

        if (current_.kind == TokenKind.equal) {
            advance();
            auto rhs = collectRhs();
            if (syntaxOnly_) {
                if (retainSyntaxTree_ && untyped) {
                    auto expression = syntaxExpression(rhs);
                    if (expression !is null) {
                        SyntaxNode[] lhs;
                        foreach (name; names)
                            lhs ~= SyntaxNode.record("NameType", [
                                SyntaxField("left", SyntaxNode.token("Expr_Name", name)),
                                SyntaxField("name", SyntaxNode.leaf(name)),
                            ]);
                        syntaxCommands_ ~= SyntaxNode.record("VarDecl", [
                            SyntaxField("keyword", SyntaxNode.token(readOnly ? "KW_Const" : "KW_Var", keyword.text)),
                            SyntaxField("lhs", SyntaxNode.array(lhs)),
                            SyntaxField("rhs", expression),
                        ]);
                    }
                } else validateTestList(rhs);
                return;
            }
            executeVarDecl(VarDecl(names, readOnly, true, rhs), mem, &spliceSyntax_);
            return;
        }

        if (isEndStatement(current_.kind)) {
            if (syntaxOnly_) return;
            executeVarDecl(VarDecl(names, readOnly, false, ""), mem);
            return;
        }

        throw new YshError(format(
            "untranslated declaration syntax at byte %s", current_.offset));
    }

    private bool tryBareDeclaration(Memory mem) {
        if (parserOptions_ !is null && !parserOptions_.get("parse_equals")) return false;
        if (current_.kind != TokenKind.name) return false;
        auto next = lexer_.peek(&spliceSyntax_);
        if (next.kind != TokenKind.equal || next.offset <= current_.offset + current_.text.length) return false;
        if (!attributeScope_) {
            auto error = new ParseError("Unexpected = (Hint: use var/setvar, or quote it)");
            error.locate(source_, next.offset);
            throw error;
        }
        const start = current_.offset;
        auto name = current_.text;
        advance();
        require(TokenKind.equal, "=");
        auto rhs = collectRhs();
        // In an attribute block the name is a command word. The equals
        // sign and the right-hand side are read in expression mode.
        if (sourceTokenTape_ !is null)
            sourceTokenTape_.expressionCommand(source_[start .. current_.offset], name, "Lit_Chars");
        if (retainSyntaxTree_) {
            auto expression = syntaxExpression(rhs);
            if (expression !is null) {
                auto target = SyntaxNode.record("NameType", [
                    SyntaxField("left", SyntaxNode.token("Lit_Chars", name)),
                    SyntaxField("name", SyntaxNode.leaf(name)),
                ]);
                syntaxCommands_ ~= SyntaxNode.record("VarDecl", [
                    SyntaxField("lhs", SyntaxNode.array([target])),
                    SyntaxField("rhs", expression),
                ]);
            }
        } else if (syntaxOnly_) validateTestList(rhs);
        else executeVarDecl(VarDecl([name], mem.collectingHayAttributes, true, rhs), mem, &spliceSyntax_);
        return true;
    }

    private SyntaxNode parseTypeExpression(bool retainSyntax = false, bool parameter = false) {
        if (current_.kind != TokenKind.name) throw new ParseError("Expected a declaration type");
        auto name = current_.text;
        if (parameter) advanceParameter();
        else advance();
        auto arguments = current_.kind == TokenKind.leftBracket ? parseParameterTypeArguments(retainSyntax) : null;
        if (parameter) skipParameterNewlines();
        return retainSyntax ? syntaxType(name, arguments) : null;
    }

    private void parseMutation(Memory mem, AssignmentScope assignmentScope) {
        auto keyword = current_;
        advance(); // setvar / setglobal
        scope (success) if (sourceTokenTape_ !is null)
            sourceTokenTape_.expressionCommand(source_[keyword.offset .. current_.offset],
                keyword.text, assignmentScope == AssignmentScope.local ? "KW_SetVar" : "KW_SetGlobal");

        string[] targets;
        string operation;
        bool contiguousOperator = true;
        size_t targetStart = current_.offset;
        int depth;

        while (true) {
            if (current_.kind == TokenKind.eof ||
                    current_.kind == TokenKind.newline ||
                    current_.kind == TokenKind.semicolon) {
                throw new YshError("expected '=' in mutation");
            }

            if (depth == 0 && current_.kind == TokenKind.equal) {
                auto target = strip(source_[targetStart .. current_.offset]);
                foreach (op; ["**", "//", "<<", ">>", "++", "+", "-", "*", "/", "%", "&", "|", "^"]) {
                    if (target.endsWith(op)) {
                        operation = op;
                        if (retainSyntaxTree_)
                            contiguousOperator = source_[targetStart .. current_.offset].endsWith(op);
                        target = strip(target[0 .. $ - op.length]);
                        break;
                    }
                }
                if (target.length == 0) {
                    throw new YshError("empty assignment target");
                }
                targets ~= target;
                advance();
                break;
            }

            if (depth == 0 && current_.kind == TokenKind.comma) {
                auto target = strip(source_[targetStart .. current_.offset]);
                if (target.length == 0) {
                    throw new YshError("empty assignment target");
                }
                targets ~= target;
                advance();
                targetStart = current_.offset;
                continue;
            }

            adjustDepth(depth, current_.kind);
            advance();
        }

        auto rhs = collectRhs();
        if (operation.length && targets.length != 1)
            throw new ParseError("augmented mutation needs one target");
        if (syntaxOnly_) {
            SyntaxNode[] lhs;
            foreach (target; targets) {
                SyntaxNode binding;
                auto name = validateAssignmentTarget(target, parserOptions_, &spliceSyntax_,
                    retainSyntaxTree_ ? &binding : null, retainSyntaxTree_ ? &syntaxCapture : null, captureBoundaries_);
                if (retainSyntaxTree_) lhs ~= binding;
                if (assignmentScope == AssignmentScope.local) variableChecker_.mutate(name);
                if (edits_ !is null) edits_.shadow(source_, current_.offset, name);
            }
            if (retainSyntaxTree_ && contiguousOperator) {
                auto expression = syntaxExpression(rhs);
                auto operatorNode = syntaxMutationOperator(operation);
                if (expression !is null && operatorNode !is null && completeSyntax(lhs))
                    syntaxCommands_ ~= SyntaxNode.record("Mutation", [
                        SyntaxField("keyword", SyntaxNode.token(assignmentScope == AssignmentScope.local ?
                            "KW_SetVar" : "KW_SetGlobal", keyword.text)),
                        SyntaxField("lhs", SyntaxNode.array(lhs)), SyntaxField("op", operatorNode),
                        SyntaxField("rhs", expression),
                    ]);
            } else validateTestList(rhs);
            return;
        }
        executeMutation(Mutation(targets, assignmentScope, rhs, operation), mem, &spliceSyntax_);
    }

    private static SyntaxNode syntaxMutationOperator(string operation) {
        string id;
        switch (operation) {
        case "": id = "Arith_Equal"; break;
        case "+": id = "Arith_PlusEqual"; break;
        case "-": id = "Arith_MinusEqual"; break;
        case "*": id = "Arith_StarEqual"; break;
        case "/": id = "Arith_SlashEqual"; break;
        case "%": id = "Arith_PercentEqual"; break;
        case "<<": id = "Arith_DLessEqual"; break;
        case ">>": id = "Arith_DGreatEqual"; break;
        case "&": id = "Arith_AmpEqual"; break;
        case "|": id = "Arith_PipeEqual"; break;
        case "^": id = "Arith_CaretEqual"; break;
        case "**": id = "Expr_DStarEqual"; break;
        case "//": id = "Expr_DSlashEqual"; break;
        default: return null;
        }
        return SyntaxNode.token(id, operation ~ "=");
    }

    private void checkTokenBraceBody(string body) {
        import std.string : stripRight;
        auto content = new Lexer(body, true, 0, true, parserOptions_);
        Token first;
        do { first = content.next(); } while (first.kind == TokenKind.newline);
        if (first.kind == TokenKind.eof || first.kind == TokenKind.semicolon)
            throw new ParseError("Expected a command inside braces");
        // Without parse_brace the closing brace is a reserved word.
        // A shell command needs a separator before that word.
        auto line = body.stripRight(" \t\r");
        if (parserOptions_ !is null && !parserOptions_.get("parse_brace") &&
                ";\n&".indexOf(line[$ - 1]) < 0)
            throw new ParseError("Expected a separator before the closing brace");
    }

    private bool scanShellFunction(out ShellFunctionDefinition definition, bool* readAhead = null,
            SourceTokenTape tape = null) {
        if (current_.kind != TokenKind.name && current_.kind != TokenKind.trueKeyword &&
                current_.kind != TokenKind.falseKeyword) return false;
        bool explicitKeyword = current_.text == "function" && completeCommandWord(source_, current_);
        if (explicitKeyword) {
            if (readAhead !is null) *readAhead = true;
            advance();
        }
        if (current_.kind != TokenKind.name && current_.kind != TokenKind.trueKeyword &&
                current_.kind != TokenKind.falseKeyword) {
            if (explicitKeyword) throw new ParseError("Expected a shell function name");
            return false;
        }
        auto start = current_.offset;
        if (start == source_.length || !asciiIdentifierStart(source_[start])) return false;
        auto end = start + 1;
        while (end < source_.length) {
            auto ch = source_[end];
            if (isCommandWhitespace(ch) || ch == '(' || ch == '{') break;
            if (ch == '=' && isShellVariableName(source_[start .. end])) return false;
            if (!asciiIdentifierContinue(ch) && "-./!=#".indexOf(ch) < 0) return false;
            ++end;
        }
        auto name = source_[start .. end];
        if (!explicitKeyword) {
            // Check for the opening parenthesis before lexing an argument
            // or redirect, either of which can contain a nested command.
            auto next = end;
            while (next < source_.length && " \t\r".indexOf(source_[next]) >= 0) ++next;
            if (next == source_.length || "(\\\n#".indexOf(source_[next]) < 0) return false;
        }
        if (readAhead !is null) *readAhead = true;
        moveTo(end);
        size_t leftParen, rightParen;
        if (current_.kind == TokenKind.leftParen) {
            leftParen = current_.offset;
            advance();
            if (current_.kind != TokenKind.rightParen) return false;
            rightParen = current_.offset;
            advance();
        } else if (!explicitKeyword) return false;
        while (current_.kind == TokenKind.newline) advance();
        const subshell = current_.kind == TokenKind.leftParen;
        if (!subshell && current_.kind != TokenKind.leftBrace) {
            auto error = new ParseError("Unexpected token while parsing a shell function body");
            error.locate(source_, current_.offset);
            throw error;
        }
        if (!subshell && tape !is null && !completeCommandWord(source_, current_))
            throw new ParseError("Expected a separate opening brace in a shell function");
        auto bodyStart = current_.offset;
        string body;
        size_t bodyEnd;
        if (subshell) {
            collectParenthesizedCommand("function body", bodyEnd);
            // The parentheses must survive definition. Each invocation
            // executes the body in a new process.
            body = source_[bodyStart .. bodyEnd];
        } else {
            body = collectBlock(false, false, true);
            bodyEnd = lastBlockEnd_;
        }
        bool redirected = isRedirectOperator(current_.kind);
        if (current_.kind == TokenKind.integer && current_.text.length <= 2) {
            auto endFd = current_.offset + current_.text.length;
            redirected = endFd < source_.length && "<>".indexOf(source_[endFd]) >= 0 &&
                !source_[endFd .. $].startsWith("<(") && !source_[endFd .. $].startsWith(">(");
        }
        // Lookahead also visits ordinary calls. Publish spans only after
        // the parser has confirmed a definition and its complete body.
        if (tape !is null) {
            if (!subshell) checkTokenBraceBody(body);
            if (explicitKeyword) tape.token(source_[0 .. "function".length], "KW_Function");
            tape.token(name, literalId(name));
            if (rightParen) {
                tape.token(source_[leftParen .. leftParen + 1], "Op_LParen");
                tape.token(source_[rightParen .. rightParen + 1], "Right_ShFunction");
            }
            if (!redirected && !subshell) {
                tape.token(source_[bodyStart .. bodyStart + 1], "Lit_LBrace");
                tape.token(source_[bodyEnd - 1 .. bodyEnd], "Lit_RBrace");
            }
        }
        definition.documentation = blockDocumentation(source_[bodyStart + 1 .. bodyEnd - 1]);
        definition.nameOffset = start;
        definition.bodyOffset = bodyStart;
        if (!redirected) definition.reflectionSource = source_[0 .. bodyEnd];
        if (redirected) {
            auto suffixStart = current_.offset;
            auto scanner = new CommandScanner(source_[suffixStart .. $], returnMode_, parserOptions_, multiline_, false, 0,
                &spliceSyntax_, trackSyntaxCursor_ ? &scannedSyntax_ : null, suffixStart, documentPreview_, hereDocumentPolicy_);
            int depth;
            size_t suffixEnd;
            while (true) {
                auto token = scanner.next();
                if (token.kind == TokenKind.eof || (!depth && (isEndStatement(token.kind) ||
                        token.kind == TokenKind.andIf || token.kind == TokenKind.orIf || isPipelineOperator(token.kind)))) {
                    suffixEnd = token.offset;
                    break;
                }
                adjustDepth(depth, token);
            }
            if (tape !is null) {
                // The scanner starts at the redirect. Keep the preceding
                // group in the same header slice, then map each deferred
                // body independently of commands following the definition.
                body = commandFragment(suffixStart, 0, suffixEnd, scanner, bodyStart, tape);
            } else {
                auto suffix = commandFragment(suffixStart, 0, suffixEnd, scanner);
                auto group = source_[bodyStart .. bodyEnd];
                body = group ~ " " ~ suffix;
                if (retainSyntaxTree_ && captureBoundaries_ !is null) {
                    captureBoundaries_.registerSyntaxCopy(body[0 .. group.length], group, 0);
                    captureBoundaries_.registerSyntaxCopy(body[group.length + 1 .. $], suffix, 0);
                }
            }
            bodyEnd = suffixStart + suffixEnd;
            auto offsets = scanner.documents().keys;
            sort(offsets);
            foreach (offset; offsets) if (offset < suffixEnd)
                definition.pendingDocuments ~= shiftedDocuments([scanner.documents()[offset]], suffixStart);
        }
        definition.name = name;
        definition.explicitKeyword = explicitKeyword;
        definition.body = body;
        definition.endOffset = bodyEnd;
        return true;
    }

    private bool tryParseShellFunction(Memory mem) {
        if (current_.kind != TokenKind.name && current_.kind != TokenKind.trueKeyword &&
                current_.kind != TokenKind.falseKeyword) return false;
        auto start = current_.offset;
        auto parser = new ProgramParser(source_[start .. $], true, returnMode_, false, parserOptions_,
            null, false, multiline_, &spliceSyntax_, true, ParameterWordMode.none, false, documentPreview_,
            hereDocumentPolicy_, retainSyntaxTree_ ? captureBoundaries_ : null);
        parser.retainSyntaxTree_ = retainSyntaxTree_;
        ShellFunctionDefinition definition;
        if (!parser.scanShellFunction(definition, null, sourceTokenTape_)) return false;
        if (sourceRewrite_ !is null) {
            // The reference skips the old signature only when the body
            // is directly a BraceGroup. With a wrapping Redirect it emits
            // the prefix and leaves the whole original definition intact.
            auto end = definition.reflectionSource is null ? start : start + definition.bodyOffset;
            sourceRewrite_.replace(source_, start, end, "proc " ~ definition.name ~ " ");
        }
        if (activeDependencies !is null) activeDependencies.shellFunctions[definition.name] = true;
        variableChecker_.enter(DefinitionKind.shellFunction);
        scope (exit) variableChecker_.leave();
        if (retainSyntaxTree_) {
            SyntaxNode[] children;
            parseNestedProgram(definition.body, attributeScope_, ReturnMode.procValue, true, &children);
            SyntaxNode body;
            if (definition.reflectionSource !is null && definition.reflectionSource[definition.bodyOffset] == '{') {
                auto rawBody = definition.reflectionSource[definition.bodyOffset + 1 .. $ - 1];
                body = syntaxBraceGroup(rawBody, children);
            } else if (children.length == 1) body = children[0];
            if (body !is null) {
                SyntaxField[] fields;
                if (definition.explicitKeyword)
                    fields ~= SyntaxField("keyword", SyntaxNode.token("KW_Function", "function"));
                fields ~= SyntaxField("name_tok", SyntaxNode.token(literalId(definition.name), definition.name));
                fields ~= SyntaxField("name", SyntaxNode.leaf(definition.name));
                fields ~= SyntaxField("body", body);
                if (definition.reflectionSource !is null)
                    fields ~= SyntaxField("code_str", SyntaxNode.leaf(definition.reflectionSource));
                syntaxCommands_ ~= SyntaxNode.record("ShFunction", fields);
            }
        } else parseNestedProgram(definition.body, attributeScope_, ReturnMode.procValue,
            definition.reflectionSource !is null);
        moveTo(start + definition.endOffset, shiftedDocuments(definition.pendingDocuments, start));
        if (!syntaxOnly_) {
            auto functionProc = new YshProc(definition.name, definition.body, mem, true, [], "", ProcSignature.init,
                true, attributeScope_, multiline_, &spliceSyntax_, hereDocumentPolicy_);
            functionProc.documentation = definition.documentation;
            functionProc.shellFunctionSource = definition.reflectionSource;
            functionProc.shellFunctionSite = mem.sourcePosition(source_, start + definition.nameOffset);
            mem.builtins.shellFunctions.define(functionProc);
            mem.lastStatus = 0;
        }
        return true;
    }

    // A signature is an expression context until the matching ')'. Keep
    // command newlines significant immediately after the closing delimiter.
    private void skipParameterNewlines() {
        while (current_.kind == TokenKind.newline) advance();
    }

    private void advanceParameter() {
        advance();
        skipParameterNewlines();
    }

    private void parseFunction(Memory mem) {
        if (parserOptions_ !is null && !parserOptions_.get("parse_func")) {
            if (sourceRewrite_ !is null)
                sourceRewrite_.unsupported(source_, current_.offset, "a typed function in OSH mode");
            throw new ParseError("func is a YSH keyword, but this is OSH.");
        }
        variableChecker_.enter(DefinitionKind.functionValue);
        scope (exit) variableChecker_.leave();
        const keyword = current_;
        advance(); // func
        if (current_.kind != TokenKind.name) {
            throw new YshError(format("expected function name at byte %s", current_.offset));
        }
        auto name = current_.text;
        advance();
        require(TokenKind.leftParen, "(");
        skipParameterNewlines();
        FunctionParameter[] parameters;
        FunctionParameter[] namedParameters;
        string restPositionalName;
        string restNamedName;
        bool namedGroup;
        SyntaxNode[][2] syntaxParams;
        SyntaxNode[2] syntaxRest;

        while (current_.kind != TokenKind.rightParen) {
            if (current_.kind == TokenKind.semicolon) {
                if (namedGroup) {
                    throw new YshError("function signature has more than one named-parameter separator");
                }
                namedGroup = true;
                advanceParameter();
                continue;
            }

            if (current_.kind == TokenKind.ellipsis) {
                advanceParameter();
                if (current_.kind != TokenKind.name) {
                    throw new YshError(format(
                        "expected rest parameter name at byte %s", current_.offset));
                }
                auto restName = current_.text;
                if (retainSyntaxTree_) syntaxRest[namedGroup] = syntaxParameter("RestParam", restName);
                advanceParameter();

                if (namedGroup) {
                    if (restNamedName.length != 0) {
                        throw new YshError("function has more than one named rest parameter");
                    }
                    restNamedName = restName;
                } else {
                    if (restPositionalName.length != 0) {
                        throw new YshError("function has more than one positional rest parameter");
                    }
                    restPositionalName = restName;
                }

                if (current_.kind == TokenKind.comma) {
                    advanceParameter();
                    if (current_.kind != TokenKind.semicolon &&
                            current_.kind != TokenKind.rightParen) {
                        throw new YshError(
                            "rest parameter must be last in its parameter group");
                    }
                } else if (current_.kind != TokenKind.semicolon &&
                        current_.kind != TokenKind.rightParen) {
                    throw new YshError(
                        "rest parameter must be last in its parameter group");
                }
                continue;
            }

            if (current_.kind != TokenKind.name) {
                throw new YshError(format(
                    "expected parameter name at byte %s", current_.offset));
            }
            auto parameterName = current_.text;
            advanceParameter();
            auto type = current_.kind == TokenKind.name ? parseTypeExpression(retainSyntaxTree_, true) : null;
            SyntaxNode defaultValue;
            string defaultSource;

            if (current_.kind == TokenKind.equal) {
                advanceParameter();
                defaultSource = collectParameterDefault();
                if (defaultSource.length == 0) {
                    throw new YshError("expected parameter default expression");
                }
                if (retainSyntaxTree_)
                    defaultValue = syntaxExpression(defaultSource, SyntaxExpressionMode.parameterDefault);
                else if (syntaxOnly_) validateExpression(defaultSource);
            }

            if (namedGroup) {
                namedParameters ~= FunctionParameter(parameterName, defaultSource);
            } else {
                parameters ~= FunctionParameter(parameterName, defaultSource);
            }
            if (retainSyntaxTree_)
                syntaxParams[namedGroup] ~= defaultSource.length && defaultValue is null ? null :
                    syntaxParameter("Param", parameterName, type, defaultValue);

            if (current_.kind == TokenKind.comma) {
                advanceParameter();
                continue;
            }
            if (current_.kind != TokenKind.semicolon &&
                    current_.kind != TokenKind.rightParen) {
                throw new YshError(format(
                    "untranslated function parameter syntax at byte %s",
                    current_.offset));
            }
        }
        require(TokenKind.rightParen, ")");
        if (current_.kind == TokenKind.fatArrow) { advance(); parseTypeExpression(); }
        const opening = current_.offset;
        if (sourceTokenTape_ !is null)
            sourceTokenTape_.expressionCommand(source_[keyword.offset .. opening], keyword.text, "KW_Func");
        auto body = collectBlock(true);
        const bodyEnd = lastBlockEnd_ - 1;
        if (edits_ !is null) edits_.declare(source_, lastBlockEnd_, false, name, namedParameters, restNamedName);

        foreach (parameter; parameters) variableChecker_.declare(parameter.name);
        foreach (parameter; namedParameters) variableChecker_.declare(parameter.name);
        if (restPositionalName.length) variableChecker_.declare(restPositionalName);
        if (restNamedName.length) variableChecker_.declare(restNamedName);
        if (retainSyntaxTree_) {
            SyntaxNode[] children;
            parseNestedProgram(body, attributeScope_, ReturnMode.functionValue, false, &children);
            auto group = syntaxBraceGroup(source_[opening + 1 .. bodyEnd], children);
            if (group is null || !completeSyntax(syntaxParams[0]) || !completeSyntax(syntaxParams[1])) return;
            auto fields = [SyntaxField("keyword", SyntaxNode.token("KW_Func", keyword.text)),
                SyntaxField("name", SyntaxNode.token("Expr_Name", name))];
            auto positional = syntaxParameterGroup(syntaxParams[0], syntaxRest[0]);
            auto named = syntaxParameterGroup(syntaxParams[1], syntaxRest[1]);
            if (namedGroup && named is null) return;
            if (positional !is null) fields ~= SyntaxField("positional", positional);
            if (named !is null) fields ~= SyntaxField("named", named);
            fields ~= SyntaxField("body", group);
            syntaxCommands_ ~= SyntaxNode.record("Func", fields);
            return;
        }
        parseNestedProgram(body, attributeScope_, ReturnMode.functionValue, false);
        if (syntaxOnly_) return;
        auto userFunction = new YshFunction(name, parameters, body, mem,
            restPositionalName, namedParameters, restNamedName, attributeScope_, multiline_, &spliceSyntax_,
            hereDocumentPolicy_);
        mem.declareLocal(name, Value.callable(userFunction));
    }

    private void parseProc(Memory mem) {
        if (parserOptions_ !is null && !parserOptions_.get("parse_proc")) {
            if (sourceRewrite_ !is null)
                sourceRewrite_.unsupported(source_, current_.offset, "a typed procedure in OSH mode");
            throw new ParseError("proc is a YSH keyword, but this is OSH.");
        }
        variableChecker_.enter(DefinitionKind.procedure);
        scope (exit) variableChecker_.leave();
        const keyword = current_;
        recordKeyword();
        advance(); // proc

        if (current_.kind == TokenKind.eof ||
                current_.kind == TokenKind.newline ||
                current_.kind == TokenKind.leftBrace ||
                current_.kind == TokenKind.leftParen) {
            throw new YshError(format(
                "expected proc name at byte %s", current_.offset));
        }

        auto nameStart = current_.offset;
        auto nameEnd = nameStart;
        while (nameEnd < source_.length &&
                !isCommandWhitespace(source_[nameEnd]) &&
                source_[nameEnd] != '(' && source_[nameEnd] != '{') {
            ++nameEnd;
        }
        auto name = source_[nameStart .. nameEnd];
        while (current_.kind != TokenKind.eof && current_.offset < nameEnd) {
            advance();
        }

        bool openSignature = true;
        FunctionParameter[] wordParameters;
        string restWordName;
        ProcSignature signature;
        SyntaxNode[][4] syntaxParams;
        SyntaxNode[3] syntaxRest;

        if (current_.kind == TokenKind.leftParen) {
            openSignature = false;
            advanceParameter();
            size_t group;
            FunctionParameter[][4] parameters;
            string[4] rest;
            bool[string] names;
            while (current_.kind != TokenKind.rightParen) {
                if (current_.kind == TokenKind.semicolon) {
                    if (++group > 3) throw new ParseError("Too many proc parameter groups");
                    advanceParameter();
                    continue;
                }
                string parameterName;
                if (current_.kind == TokenKind.ellipsis) {
                    if (group == 3) throw new ParseError("Rest param isn't allowed for blocks");
                    advanceParameter();
                    if (current_.kind != TokenKind.name) throw new ParseError("Expected proc rest parameter name");
                    parameterName = current_.text;
                    rest[group] = parameterName;
                    if (retainSyntaxTree_) syntaxRest[group] = syntaxParameter("RestParam", parameterName);
                    advanceParameter();
                    if (current_.kind == TokenKind.comma) advanceParameter();
                    if (current_.kind != TokenKind.semicolon && current_.kind != TokenKind.rightParen)
                        throw new ParseError("Proc rest parameter must be last in its group");
                } else {
                    if (current_.kind != TokenKind.name) throw new ParseError("Expected proc parameter name");
                    parameterName = current_.text;
                    advanceParameter();
                    SyntaxNode type, defaultValue;
                    if (current_.kind == TokenKind.name) {
                        auto typeName = current_.text;
                        advanceParameter();
                        bool parameterized = current_.kind == TokenKind.leftBracket;
                        if (group == 0 && (parameterized || (typeName != "Str" && typeName != "Ref")))
                            throw new ParseError("Word params may only have type Str or Ref");
                        if (group == 3 && (parameterized || typeName != "Command"))
                            throw new ParseError("Block param must have type Command");
                        auto arguments = parameterized ? parseParameterTypeArguments(retainSyntaxTree_) : null;
                        skipParameterNewlines();
                        if (retainSyntaxTree_) type = syntaxType(typeName, arguments);
                    }
                    string defaultSource;
                    if (current_.kind == TokenKind.equal) {
                        advanceParameter();
                        defaultSource = collectParameterDefault();
                        if (!defaultSource.length) throw new ParseError("Expected proc parameter default expression");
                        if (retainSyntaxTree_)
                            defaultValue = syntaxExpression(defaultSource, SyntaxExpressionMode.parameterDefault);
                        else validateExpression(defaultSource);
                    }
                    parameters[group] ~= FunctionParameter(parameterName, defaultSource);
                    if (retainSyntaxTree_)
                        syntaxParams[group] ~= defaultSource.length && defaultValue is null ? null :
                            syntaxParameter("Param", parameterName, type, defaultValue);
                    if (group == 3 && parameters[group].length > 1)
                        throw new ParseError("Only one block param is allowed");
                    if (current_.kind == TokenKind.comma) advanceParameter();
                    else if (current_.kind != TokenKind.semicolon && current_.kind != TokenKind.rightParen)
                        throw new ParseError("Expected comma or parameter-group separator");
                }
                if (parameterName in names) throw new ParseError("Duplicate proc parameter " ~ parameterName);
                names[parameterName] = true;
            }
            require(TokenKind.rightParen, ")");
            wordParameters = parameters[0];
            restWordName = rest[0];
            signature.positional = parameters[1];
            signature.restPositional = rest[1];
            signature.named = parameters[2];
            signature.restNamed = rest[2];
            signature.hasBlock = parameters[3].length != 0;
            if (signature.hasBlock) signature.block = parameters[3][0];
        }

        auto bodyStart = current_.offset;
        if (sourceTokenTape_ !is null) {
            // Only proc names use the shell lexer. Expression mode begins
            // immediately after the name, even for an open signature.
            sourceTokenTape_.token(name, syntaxProcName(name) ? "Lit_Chars" : null);
            if (nameEnd < bodyStart) sourceTokenTape_.expressionSpan(source_[nameEnd .. bodyStart]);
        }
        auto body = collectBlock();
        const bodyEnd = lastBlockEnd_;
        if (edits_ !is null) edits_.declare(source_, bodyEnd, true, name, signature.named, signature.restNamed);
        foreach (parameter; wordParameters) variableChecker_.declare(parameter.name);
        foreach (parameter; signature.positional) variableChecker_.declare(parameter.name);
        foreach (parameter; signature.named) variableChecker_.declare(parameter.name);
        if (restWordName.length) variableChecker_.declare(restWordName);
        if (signature.restPositional.length) variableChecker_.declare(signature.restPositional);
        if (signature.restNamed.length) variableChecker_.declare(signature.restNamed);
        if (signature.hasBlock) variableChecker_.declare(signature.block.name);
        if (retainSyntaxTree_) {
            SyntaxNode[] children;
            parseNestedProgram(body, attributeScope_, ReturnMode.procValue, false, &children);
            auto group = syntaxBraceGroup(source_[bodyStart + 1 .. bodyEnd - 1], children);
            auto sig = syntaxProcSignature(openSignature, syntaxParams, syntaxRest);
            if (group !is null && sig !is null && syntaxProcName(name))
                syntaxCommands_ ~= SyntaxNode.record("Proc", [
                    SyntaxField("keyword", SyntaxNode.token("KW_Proc", keyword.text)),
                    SyntaxField("name", SyntaxNode.token("Lit_Chars", name)),
                    SyntaxField("sig", sig),
                    SyntaxField("body", group),
                ]);
            return;
        }
        parseNestedProgram(body, attributeScope_, ReturnMode.procValue, false);
        if (syntaxOnly_) return;
        auto userProc = new YshProc(name, body, mem, openSignature,
            wordParameters, restWordName, signature, false, attributeScope_, multiline_, &spliceSyntax_,
            hereDocumentPolicy_);
        userProc.documentation = blockDocumentation(source_[bodyStart + 1 .. bodyEnd - 1]);
        mem.declareLocal(name, Value.proc(userProc));
    }

    private static bool syntaxProcName(string name) {
        if (literalId(name) != "Lit_Chars") return false;
        foreach (ch; name) {
            if (!(asciiIdentifierContinue(ch) || ch == '.' || ch == '-' || cast(ubyte)ch >= 128)) return false;
        }
        return true;
    }

    private static SyntaxNode syntaxProcSignature(bool open, ref SyntaxNode[][4] parameters,
            ref SyntaxNode[3] rest) {
        if (open) {
            static SyntaxNode openSignature;
            if (openSignature is null) {
                openSignature = SyntaxNode.record("proc_sig.Open", []);
                openSignature.trackIdentity = true;
            }
            return openSignature;
        }
        SyntaxField[] fields;
        foreach (i, name; ["word", "positional", "named"]) {
            if (!completeSyntax(parameters[i])) return null;
            auto group = syntaxParameterGroup(parameters[i], rest[i]);
            if (group !is null) fields ~= SyntaxField(name, group);
        }
        if (parameters[3].length) {
            if (parameters[3][0] is null) return null;
            fields ~= SyntaxField("block_param", parameters[3][0]);
        }
        return SyntaxNode.record("proc_sig.Closed", fields);
    }

    private static SyntaxNode syntaxParameterGroup(SyntaxNode[] parameters, SyntaxNode rest) {
        if (!parameters.length && rest is null) return null;
        auto fields = [SyntaxField("params", SyntaxNode.array(parameters))];
        if (rest !is null) fields ~= SyntaxField("rest_of", rest);
        return SyntaxNode.record("ParamGroup", fields);
    }

    private static SyntaxNode syntaxParameter(string kind, string name, SyntaxNode type = null,
            SyntaxNode defaultValue = null) {
        auto fields = [SyntaxField("blame_tok", SyntaxNode.token("Expr_Name", name)),
            SyntaxField("name", SyntaxNode.leaf(name))];
        if (type !is null) fields ~= SyntaxField("type", type);
        if (defaultValue !is null) fields ~= SyntaxField("default_val", defaultValue);
        return SyntaxNode.record(kind, fields);
    }

    private static SyntaxNode syntaxType(string name, SyntaxNode[] arguments) {
        auto fields = [SyntaxField("tok", SyntaxNode.token("Expr_Name", name)),
            SyntaxField("name", SyntaxNode.leaf(name))];
        if (arguments.length) fields ~= SyntaxField("params", SyntaxNode.array(arguments));
        return SyntaxNode.record("TypeExpr", fields);
    }

    private static ProcDocumentation blockDocumentation(string body) {
        auto doc = rawBlockDocumentation(body);
        if (doc.text.length) doc.text = doc.text[1 .. $]; // GetDocComment removes one leading byte.
        return doc;
    }

    private static ProcDocumentation rawBlockDocumentation(string body) {
        // ParseBraceGroup enables the doc token after the initial newline.
        // Blank lines and ordinary comments do not consume that position.
        bool afterNewline;
        for (size_t offset; offset < body.length;) {
            auto ch = body[offset];
            if (" \t\r\n".indexOf(ch) >= 0) {
                if (ch == '\n') afterNewline = true;
                ++offset;
                continue;
            }
            if (body[offset .. $].startsWith("\\\n")) {
                offset += 2;
                continue;
            }
            if (ch != '#') break;
            auto end = offset;
            while (end < body.length && body[end] != '\n') ++end;
            if (afterNewline && body[offset .. end].startsWith("###")) {
                return ProcDocumentation(body[offset + 3 .. end], true);
            }
            offset = end;
        }
        return ProcDocumentation.init;
    }

    private SyntaxNode[] parseParameterTypeArguments(bool retainSyntax = false) {
        SyntaxNode[] arguments;
        require(TokenKind.leftBracket, "[");
        skipParameterNewlines();
        while (true) {
            if (current_.kind != TokenKind.name) throw new ParseError("Expected parameter type");
            auto name = current_.text;
            advanceParameter();
            auto nested = current_.kind == TokenKind.leftBracket ? parseParameterTypeArguments(retainSyntax) : null;
            skipParameterNewlines();
            if (retainSyntax) arguments ~= syntaxType(name, nested);
            if (current_.kind != TokenKind.comma) break;
            advanceParameter();
        }
        require(TokenKind.rightBracket, "]");
        return arguments;
    }

    private struct ShellDeclarationFlags {
        bool indexed, associative, globalScope;
        bool integerFlag, caseFlag;
        string tracePrefix;
        bool printVariables, printFunctionSource, printFunctionNames;
        char readOnly = '\0';
        char exported = '\0';
        NameRefFlag nameRef;

        @property ValueKind arrayKind() const {
            return associative ? ValueKind.bashAssocValue : indexed ? ValueKind.bashArrayValue : ValueKind.nullValue;
        }

        @property bool queries() const { return printVariables || printFunctionSource || printFunctionNames; }

        @property bool writesGlobal(string command) const { return globalScope && command != "local"; }

        bool consume(string word) {
            if (word.length < 2 || (word[0] != '-' && word[0] != '+')) return false;
            const sign = word[0];
            auto updated = this;
            foreach (flag; word[1 .. $]) {
                if (sign == '+' && "nrx".indexOf(flag) < 0) return false;
                switch (flag) {
                case 'a': updated.indexed = true; break;
                case 'A': updated.associative = true; break;
                case 'g': updated.globalScope = true; break;
                case 'i': updated.integerFlag = true; break;
                case 'l': case 'u': updated.caseFlag = true; break;
                case 'p': updated.printVariables = true; break;
                case 'f': updated.printFunctionSource = true; break;
                case 'F': updated.printFunctionNames = true; break;
                case 'r': updated.readOnly = sign; break;
                case 'x': updated.exported = sign; break;
                case 'n': updated.nameRef = sign == '-' ? NameRefFlag.set : NameRefFlag.clear; break;
                default: return false;
                }
            }
            this = updated;
            return true;
        }

        bool checkTypeFlags(string command, Memory mem) {
            if (mem.options.get("ignore_flags_not_impl")) return true;
            if (integerFlag) {
                mem.diagnostic("'" ~ command ~ "' doesn't implement flag -i (shopt --set ignore_flags_not_impl)");
                mem.lastStatus = 2;
                return false;
            }
            if (caseFlag) {
                mem.diagnostic("Warning: OSH doesn't implement flags -l or -u (shopt --set ignore_flags_not_impl)");
                caseFlag = false;
            }
            return true;
        }

        void applyTo(Memory mem, string name, scope Value* value = null) const {
            auto exportMode = mem.options.get("allexport") ? '-' : exported;
            mem.declareShellLocal(name, value, nameRef, readOnly, exportMode, globalScope);
        }
    }

    private void parseShellDeclare(Memory mem) {
        auto command = current_.text;
        string tracePrefix = command;
        HistoryWordSpan[] historyWords;
        if (historyTrail_ !is null) historyWords ~= historyWordSpan(current_.offset, lexer_.offset);
        advance();
        ShellDeclarationFlags flags;
        bool options = true;
        // These flags must be known before a literal compound assignment is
        // parsed because -A selects how its initializer keys are read.
        while (!isEndStatement(current_.kind) &&
                (source_[current_.offset] == '-' || source_[current_.offset] == '+')) {
            auto start = current_.offset;
            auto end = start;
            while (end < source_.length && !isCommandWhitespace(source_[end])) ++end;
            auto word = source_[start .. end];
            if (word == "--") {
                tracePrefix ~= " --";
                if (historyTrail_ !is null) historyWords ~= historyWordSpan(start, end);
                moveTo(end);
                options = false;
                break;
            }
            if (!flags.consume(word)) break;
            tracePrefix ~= " " ~ word;
            if (historyTrail_ !is null) historyWords ~= historyWordSpan(start, end);
            moveTo(end);
        }
        auto start = current_.offset;
        size_t end;
        const savedSyntax = syntaxOnly_;
        scope (exit) syntaxOnly_ = savedSyntax;
        if (!syntaxOnly_ && !flags.queries && !isEndStatement(current_.kind) &&
                !flags.checkTypeFlags(command, mem))
            syntaxOnly_ = true;  // Consume a rejected initializer without publishing it.
        flags.tracePrefix = tracePrefix ~ " ";
        auto assignmentFlags = flags;
        assignmentFlags.globalScope = flags.writesGlobal(command);
        if (!flags.queries && tryRetainedAssignment(mem, &assignmentFlags, historyTrail_ is null ? null : &end)) {
            if (historyTrail_ !is null) historyTrail_.words = historyWords ~ historyWordSpan(start, end);
            return;
        }
        string[] words;
        while (!isEndStatement(current_.kind) && current_.kind != TokenKind.leftBrace) {
            start = current_.offset;
            words ~= readCommandWord(mem, false, WordUse.assignmentBuiltin, true, historyTrail_ is null ? null : &end);
            if (historyTrail_ !is null) historyWords ~= historyWordSpan(start, end);
        }
        if (historyTrail_ !is null) historyTrail_.words = historyWords;
        rejectAssignmentBlock();
        if (!syntaxOnly_) {
            mem.trace.assignmentBuiltin(tracePrefix, words, mem);
            try { runShellDeclarations(command, words, mem, flags, options); }
            catch (UsageError error) {
                mem.diagnostic(command ~ ": " ~ error.msg);
                mem.lastStatus = error.status;
            }
        }
    }

    private void rejectAssignmentBlock() {
        if (current_.kind != TokenKind.leftBrace) return;
        parseBlockArgument(collectBlock(), false);
        if (!isEndStatement(current_.kind)) throw new ParseError("Unexpected words after block argument");
        if (!syntaxOnly_) throw new FatalRuntimeError("ShAssignment builtins don't accept blocks");
    }

    private static int printDeclaredFunctions(string command, string[] names, bool printSource, Memory mem) {
        if (!names.length) {
            if (printSource) throw new UsageError("'" ~ command ~ "' with -f expects function names");
            names = mem.builtins.shellFunctions.keys;
            sort(names);
            foreach (name; names) mem.outputFile.writeln("declare -f ", name);
            return 0;
        }
        int status;
        foreach (name; names) {
            const value = mem.builtins.shellFunctions.find(name);
            if (value is null || value.kind != ValueKind.procValue) { status = 1; continue; }
            auto proc = cast(YshProc)value.callableValue;
            if (mem.options.get("extdebug")) {
                const site = proc.shellFunctionSite;
                const file = site.pathLabel ? site.label :
                    site.label == "[ stdin ]" || site.label == "[ -c flag ]" ? "main" : "?";
                mem.outputFile.writeln(name, " ", site.line, " ", file);
            } else mem.outputFile.writeln(printSource ? proc.renderShellFunction() : name);
        }
        return status;
    }

    package static int printAssignmentVariables(string command, string[] names, Memory mem, ValueKind kind) {
        ShellDeclarationFlags flags;
        flags.printVariables = true;
        if (command == "readonly") flags.readOnly = '-';
        else flags.exported = '-';
        flags.indexed = kind == ValueKind.bashArrayValue;
        flags.associative = kind == ValueKind.bashAssocValue;
        return printDeclaredVariables(command, names, flags, mem);
    }

    private static int printDeclaredVariables(string command, string[] names,
            ShellDeclarationFlags flags, Memory mem) {
        import yshd.traps : shellQuote;
        import yshd.value : shellArrayKeys;
        auto scope_ = DeclarationScope.reading;
        if (command == "local") {
            if (flags.globalScope && !mem.atTopLevel()) return 1;
            scope_ = DeclarationScope.local;
        } else if (flags.globalScope) scope_ = DeclarationScope.global;
        bool printAll = !names.length;
        Cell[string] cells;
        if (printAll) {
            cells = mem.printableDeclarations(scope_);
            names = cells.keys;
            sort(names);
        }
        size_t count;
        foreach (name; names) {
            auto cell = printAll ? cells[name] : mem.printableDeclaration(name, scope_);
            if (cell is null) {
                mem.writeDiagnostic(formatSourcePrefix(mem.currentCommandLocation) ~
                    "osh: " ~ command ~ ": " ~ shellQuote(name) ~ " is not defined");
                continue;
            }
            if (cell.shellUndefined ||
                    (flags.readOnly && cell.readOnly != (flags.readOnly == '-')) ||
                    (flags.exported && cell.exported != (flags.exported == '-')) ||
                    (flags.nameRef != NameRefFlag.unchanged && cell.nameRef != (flags.nameRef == NameRefFlag.set)))
                continue;
            const array = cell.value.kind == ValueKind.bashArrayValue;
            const assoc = cell.value.kind == ValueKind.bashAssocValue;
            if ((flags.indexed && !array) || (flags.associative && !assoc)) continue;
            string rhs;
            if (cell.value.kind == ValueKind.stringValue) rhs = maybeShellQuote(cell.value.stringValue);
            else if (array || assoc) {
                auto keys = shellArrayKeys(cell.value);
                if (assoc) sort(keys);
                bool sparse;
                if (array) foreach (index, key; keys) if (key != to!string(index)) {
                    sparse = true;
                    break;
                }
                string[] elements;
                foreach (key; keys) {
                    auto prefix = assoc ? "[" ~ shellQuote(key) ~ "]=" : sparse ? "[" ~ key ~ "]=" : "";
                    elements ~= prefix ~ maybeShellQuote(cell.value.shellContainer.find(key).stringValue);
                }
                rhs = "(" ~ elements.join(" ") ~ ")";
            } else continue;

            if (flags.printVariables) {
                string attrs;
                if (cell.nameRef) attrs ~= 'n';
                if (cell.readOnly) attrs ~= 'r';
                if (cell.exported) attrs ~= 'x';
                if (array) attrs ~= 'a';
                if (assoc) attrs ~= 'A';
                mem.outputFile.write("declare -", attrs.length ? attrs : "-", " ");
            }
            mem.outputFile.writeln(name, "=", rhs);
            ++count;
        }
        return printAll || count == names.length ? 0 : 1;
    }

    private void runShellDeclarations(string command, string[] words, Memory mem,
            ShellDeclarationFlags flags = ShellDeclarationFlags.init, bool options = true,
            Value[size_t] arrayValues = null, size_t firstWord = 0) {
        if (options) {
            size_t index;
            while (index < words.length && flags.consume(words[index])) ++index;
            if (index < words.length && words[index] == "--") ++index;
            else if (index < words.length && words[index].length > 1 &&
                    (words[index][0] == '-' || words[index][0] == '+'))
                throw new UsageError("doesn't accept option " ~ words[index]);
            firstWord += index;
            words = words[index .. $];
        }
        if (flags.printFunctionSource || flags.printFunctionNames) {
            mem.lastStatus = printDeclaredFunctions(command, words, flags.printFunctionSource, mem);
            return;
        }
        if (flags.printVariables || !words.length) {
            mem.lastStatus = printDeclaredVariables(command, words, flags, mem);
            return;
        }
        if (!flags.checkTypeFlags(command, mem)) return;
        flags.globalScope = flags.writesGlobal(command);
        foreach (offset, word; words) {
            string name, text;
            bool append;
            if (splitTempBinding(word, name, text, &append)) {
                if (auto array = (firstWord + offset) in arrayValues) {
                    flags.applyTo(mem, name, array);
                    continue;
                }
                if (flags.arrayKind != ValueKind.nullValue)
                    throw new UsageError("Expected an initializer list for a shell array");
                import yshd.assignment_builtins : declarationString;
                auto cell = append ? mem.getShellDeclarationCell(name, flags.nameRef, flags.globalScope) : null;
                auto value = declarationString(cell, text, append);
                flags.applyTo(mem, name, &value);
            } else {
                name = word;
                if (!isShellVariableName(name))
                    throw new FatalRuntimeError("Invalid shell declaration operand " ~ word);
                if (flags.arrayKind != ValueKind.nullValue) {
                    auto cell = mem.getShellDeclarationCell(name, flags.nameRef, flags.globalScope);
                    if (cell is null || cell.value.kind != flags.arrayKind) {
                        auto array = Value.shellArray(new YshDict(), flags.arrayKind == ValueKind.bashAssocValue);
                        flags.applyTo(mem, name, &array);
                        continue;
                    }
                }
                flags.applyTo(mem, name);
            }
        }
        mem.lastStatus = 0;
    }

    /// Retained assignments have their own lvalues and array values. They do
    /// not turn a typed List/Dict/Eggex into a shell container.
    private bool tryRetainedAssignment(Memory mem, const ShellDeclarationFlags* declaration = null,
            size_t* sourceEnd = null) {
        auto subEpoch = syntaxOnly_ ? 0 : mem.commandSubEpoch;
        if (current_.kind != TokenKind.name) return false;
        auto start = current_.offset;
        auto name = current_.text;
        auto offset = start + name.length;
        string indexSource;
        bool indexed;
        if (offset < source_.length && source_[offset] == '[') {
            auto close = substitutionClose(source_, offset, '[', ']');
            indexSource = source_[offset + 1 .. close];
            if (!indexSource.strip().length) throw new ParseError("Shell array index cannot be empty");
            indexed = true;
            offset = close + 1;
        }
        bool append = offset + 1 < source_.length && source_[offset .. offset + 2] == "+=";
        if (append) offset += 2;
        else if (offset < source_.length && source_[offset] == '=') ++offset;
        else return false;
        bool compound = offset < source_.length && source_[offset] == '(';
        // Declaration operands are NAME=value words, never arithmetic
        // lvalues. Do not execute a subscript while parsing builtin arguments.
        if (indexed && declaration !is null) return false;
        if (indexed && compound) {
            auto error = new ParseError("Unexpected left paren (might need a space before it)");
            error.locate(source_, offset);
            throw error;
        }
        if (!indexed && !append && !compound) return false;
        if (sourceRewrite_ !is null && declaration is null) {
            // Lossless OSH parsing leaves the index and value unvisited.
            if (!indexed || compound)
                sourceRewrite_.unsupported(source_, start, "a compound or append assignment");
            sourceRewrite_.replace(source_, start, start, "setvar ");
        }
        const captureSyntax = retainSyntaxTree_ && declaration is null;
        SyntaxNode assignmentValue, assignmentIndex;
        import yshd.state : Cell;
        Cell cell;
        if (!syntaxOnly_) {
            cell = declaration !is null ? mem.getShellDeclarationCell(name, declaration.nameRef, declaration.globalScope)
                : mem.getShellAssignmentCell(name);
        }
        if (!syntaxOnly_ && append && !indexed && !compound && cell !is null &&
                (cell.value.kind == ValueKind.bashArrayValue || cell.value.kind == ValueKind.bashAssocValue))
            throw new FatalRuntimeError("Can't append a string to a shell array");
        // A retained initializer or append writes through the existing
        // binding before declaration flags can clear its readonly attribute.
        if (cell !is null && cell.readOnly)
            throw new FatalRuntimeError("Can't assign to readonly shell variable " ~ name);
        if (!syntaxOnly_ && cell !is null && !cell.shellUndefined && cell.value.kind != ValueKind.stringValue &&
                cell.value.kind != ValueKind.bashArrayValue && cell.value.kind != ValueKind.bashAssocValue)
            throw new FatalRuntimeError("Cannot use shell assignment on " ~ kindName(cell.value));
        bool isAssociative = declaration !is null && declaration.arrayKind == ValueKind.bashAssocValue ||
            (!syntaxOnly_ && cell !is null && cell.value.kind == ValueKind.bashAssocValue);
        auto elements = new YshDict();
        void assignRetained(Value value) {
            if (declaration !is null) declaration.applyTo(mem, name, &value);
            else mem.setShellVar(name, value, !indexed && mem.options.get("allexport"), indexed);
        }
        auto captures = AssignmentCaptureScope(!syntaxOnly_ && declaration !is null ? mem : null);
        moveTo(offset);
        if (compound) {
            auto items = readShellArrayElements(mem, sourceEnd, captureSyntax ? &assignmentValue : null);
            if (declaration !is null) rejectAssignmentBlock();
            string[] trailing;
            if (!isEndStatement(current_.kind)) {
                if (declaration is null) trailing = collectTempBindingSources();
                if (!isEndStatement(current_.kind)) rejectArrayBinding(start);
            }
            if (!syntaxOnly_) {
                // Publish the destination after expansion but before evaluating
                // arithmetic indices. Aliases and later indices see each write.
                if (declaration !is null)
                    mem.trace.initializer(name, append, items, mem, declaration.tracePrefix);
                if (cell !is null && (cell.value.kind == ValueKind.bashArrayValue ||
                        cell.value.kind == ValueKind.bashAssocValue)) {
                    if (declaration !is null && declaration.arrayKind != ValueKind.nullValue &&
                            declaration.arrayKind != cell.value.kind)
                        throw new FatalRuntimeError("Can't convert between indexed and associative arrays");
                    elements = cell.value.shellContainer;
                    assignRetained(cell.value);
                    if (!append) elements.clear();
                } else {
                    if (append && cell !is null && !cell.shellUndefined && cell.value.kind == ValueKind.stringValue) {
                        if (mem.options.get("strict_array"))
                            throw new FatalRuntimeError("Can't convert Str to shell array (strict_array)");
                        elements.set("0", cell.value);
                    }
                    assignRetained(Value.shellArray(elements, isAssociative));
                }
                initializeShellArray(mem, isAssociative, elements, items);
                if (declaration is null) mem.trace.initializer(name, append, items, mem);
                if (trailing.length) prepareAssignmentOnly(trailing, mem)();
            }
            if (trailing.length) assignmentValue = null;
        } else {
            BraceWordPart[] parts;
            string value;
            if (indexed && syntaxOnly_) {
                auto arithmetic = parseShellArithmetic(indexSource, parserOptions_);
                if (captureSyntax && (parserOptions_ is null || !parserOptions_.get("no_parse_sh_arith")))
                    assignmentIndex = arithmetic.syntaxNode(&syntaxCapture);
            }
            if (sourceEnd !is null) *sourceEnd = offset;
            if (offset < source_.length && !isCommandWhitespace(source_[offset]) && !isEndStatement(current_.kind))
                value = readScalarWord(mem, false, false, false, captureSyntax ? &parts : null,
                    false, sourceEnd, TildeMode.assignment)
                    .text(syntaxOnly_);
            if (captureSyntax)
                assignmentValue = parts.length ? syntaxWord(parts, &syntaxCapture, SyntaxTilde.assignment)
                    : SyntaxNode.group("rhs_word.Empty", []);
            string[] trailing;
            if (declaration !is null) rejectAssignmentBlock();
            else if (!isEndStatement(current_.kind)) trailing = collectTempBindingSources();
            if (!isEndStatement(current_.kind)) throw new ParseError("Unexpected words after shell assignment");
            if (trailing.length) assignmentValue = null;
            if (!syntaxOnly_) {
                if (declaration !is null)
                    mem.trace.assignment(declaration.tracePrefix ~ name, append ? "+=" : "=", Value.str(value), mem);
                if (indexed || isAssociative || (cell !is null && cell.value.kind == ValueKind.bashArrayValue)) {
                    if (declaration !is null && declaration.nameRef == NameRefFlag.set)
                        throw new FatalRuntimeError("nameref must be a string");
                    if (cell !is null && (cell.value.kind == ValueKind.bashArrayValue || cell.value.kind == ValueKind.bashAssocValue))
                        elements = cell.value.shellContainer;
                    else if (cell !is null && cell.value.kind == ValueKind.stringValue && !isAssociative)
                        elements.set("0", cell.value);
                    string key = "0";
                    if (indexed) {
                        if (isAssociative) {
                            try { key = parseShellArithmetic(indexSource, parserOptions_)
                                .evaluateIndex(Value.shellArray(elements, true), mem); }
                            catch (FatalRuntimeError error) {
                                error.locate(source_, start, name.length + 1);
                                throw error;
                            }
                        } else {
                            import std.bigint : toDecimalString;
                            auto index = evaluateShellArithmetic(indexSource, mem);
                            if (index < 0) {
                                import yshd.arith : shellArrayLength;
                                auto length = shellArrayLength(elements);
                                if (index + length < 0) {
                                    auto error = new FatalRuntimeError("fatal: Index " ~ toDecimalString(index)
                                        ~ " is out of bounds for array of length " ~ toDecimalString(length));
                                    error.locate(source_, start, name.length + 1);
                                    throw error;
                                }
                                index += length;
                            }
                            key = toDecimalString(index);
                        }
                    }
                    if (append) if (auto prior = elements.find(key)) value = prior.stringValue ~ value;
                    elements.set(key, Value.str(value));
                    assignRetained(Value.shellArray(elements, isAssociative));
                } else {
                    if (append && cell !is null && !cell.shellUndefined) value = cell.value.stringValue ~ value;
                    assignRetained(Value.str(value));
                }
                if (trailing.length) prepareAssignmentOnly(trailing, mem)();
            }
        }
        if (captureSyntax && assignmentValue !is null && (!indexed || assignmentIndex !is null)) {
            auto spelling = indexed ? name ~ "[" : source_[start .. offset];
            auto left = SyntaxNode.token(indexed ? "Lit_ArrayLhsOpen" : "Lit_VarLike", spelling);
            auto binding = SyntaxShellBinding(left, name, assignmentValue, assignmentIndex, append);
            syntaxCommands_ ~= syntaxBoundCommand([], [binding]);
        }
        if (!syntaxOnly_) mem.lastStatus = declaration is null && mem.commandSubEpoch != subEpoch ? mem.commandSubLastStatus : 0;
        return true;
    }

    private struct InitializerItem {
        string value;
        string key;
        bool keyed, append;

        string asWord() const {
            return keyed ? "[" ~ key ~ (append ? "]+=" : "]=") ~ value : value;
        }
    }

    // core/bash_impl.py chooses the associative form from the first item.
    // A trailing key in a list of alternating keys and values gets an empty value.
    private static void initializeShellArray(Memory mem, bool associative, YshDict elements,
            InitializerItem[] items) {
        import std.bigint : toDecimalString;
        import yshd.arith : initializerIndex, shellArrayLength;
        if (!items.length) return;
        if (associative && !items[0].keyed) {
            if (mem.options.get("strict_array"))
                throw new FatalRuntimeError("Associative arrays require explicit keys (strict_array)");
            for (size_t i = 0; i < items.length; i += 2)
                elements.set(items[i].asWord(), Value.str(i + 1 < items.length ? items[i + 1].asWord() : ""));
            return;
        }
        BigInt nextIndex;
        if (!associative) nextIndex = shellArrayLength(elements);
        foreach (item; items) {
            string key = item.key;
            if (!associative) {
                if (item.keyed) nextIndex = initializerIndex(key, mem);
                key = toDecimalString(nextIndex);
                ++nextIndex;
            } else if (!item.keyed) {
                throw new FatalRuntimeError("Missing associative array key");
            }
            auto value = item.value;
            if (item.append) if (auto prior = elements.find(key)) value = prior.stringValue ~ value;
            elements.set(key, Value.str(value));
        }
    }

    private InitializerItem[] readShellArrayElements(Memory mem, size_t* sourceEnd = null, SyntaxNode* syntax = null) {
        InitializerItem[] items;
        SyntaxNode[] initializer;
        if (current_.kind == TokenKind.leftParen) lexer_.enterShellArrayLiteral();
        if (sourceTokenTape_ !is null) sourceTokenTape_.token(source_[current_.offset .. lexer_.offset], "Op_LParen");
        require(TokenKind.leftParen, "(");
        while (current_.kind != TokenKind.rightParen) {
            if (current_.kind == TokenKind.eof) throw new ParseError("Unterminated shell array literal");
            if (current_.kind == TokenKind.newline) { advance(); continue; }
            string key;
            const start = current_.offset;
            BraceWordPart[] parts;
            size_t end;
            // Lossless inspection sees the entire [key]+=value as one
            // shell word, including the language's quoted-join checks.
            if (sourceTokenTape_ is null && atInitializerKey()) {
                auto keySource = collectBracketedExpression("shell array index");
                bool append = current_.kind == TokenKind.plus;
                if (append) advance();
                auto valueOffset = current_.offset + 1;
                require(TokenKind.equal, "=");
                auto parser = new ProgramParser(keySource, syntaxOnly_, returnMode_, true, parserOptions_,
                    null, false, false, &spliceSyntax_, true, ParameterWordMode.none, false, null,
                    hereDocumentPolicy_);
                auto inspect = syntax !is null;
                key = parser.readScalarWord(mem, false, false, false, inspect ? &parts : null,
                    false, &end, TildeMode.literal).text(syntaxOnly_);
                if (end != keySource.length) throw new ParseError("Expected a single shell word as array key");
                auto keyTree = syntax is null ? null : syntaxWord(parts, &syntaxCapture);
                parts = null;
                string value;
                if (valueOffset < source_.length && !isCommandWhitespace(source_[valueOffset]) &&
                        current_.kind != TokenKind.rightParen && !isEndStatement(current_.kind)) {
                    value = readScalarWord(mem, false, false, false, inspect ? &parts : null, false, &end,
                        TildeMode.assignment)
                        .text(syntaxOnly_);
                }
                if (syntax !is null) {
                    auto valueTree = parts.length ? syntaxWord(parts, &syntaxCapture, SyntaxTilde.assignment)
                        : SyntaxNode.group("w", []);
                    initializer ~= keyTree is null || valueTree is null ? null : SyntaxNode.record("AssocPair", [
                        SyntaxField("key", keyTree), SyntaxField("value", valueTree),
                        SyntaxField("has_plus", SyntaxNode.leaf(append ? "T" : "F")),
                    ]);
                }
                if (!syntaxOnly_) items ~= InitializerItem(value, key, true, append);
            } else {
                auto words = readCommandWord(mem, false, WordUse.argument, true, &end,
                    syntax !is null || sourceTokenTape_ !is null ? &parts : null);
                if (sourceTokenTape_ !is null) sourceTokenTape_.word(source_[start .. end], parts);
                if (syntax !is null) {
                    auto word = syntaxWord(parts, &syntaxCapture);
                    initializer ~= word is null ? null
                        : SyntaxNode.record("InitializerWord.ArrayWord", [SyntaxField("w", word)]);
                }
                if (!syntaxOnly_) foreach (word; words) items ~= InitializerItem(word);
            }
        }
        if (syntax !is null && completeSyntax(initializer))
            *syntax = SyntaxNode.group("w", [SyntaxNode.record("word_part.InitializerLiteral", [
                SyntaxField("left", SyntaxNode.token("Op_LParen", "(")),
                SyntaxField("pairs", SyntaxNode.array(initializer)),
                SyntaxField("right", SyntaxNode.token("Right_Initializer", ")")),
            ])]);
        if (sourceEnd !is null) *sourceEnd = lexer_.offset;
        if (sourceTokenTape_ !is null) sourceTokenTape_.token(source_[current_.offset .. lexer_.offset], "Right_Initializer");
        advance(); // )
        return items;
    }

    private void rejectArrayBinding(size_t start) {
        auto error = new ParseError("Environment bindings can't contain array literals");
        error.locate(source_, start, source_[start .. $].indexOf('=') + 1);
        throw error;
    }

    private size_t shellArrayInitializerOpen() const {
        if (current_.kind != TokenKind.name || !isShellVariableName(current_.text)) return 0;
        auto end = current_.offset + current_.text.length;
        if (source_[end .. $].startsWith("+=")) ++end;
        if (end == source_.length || source_[end] != '=') return 0;
        auto open = end + 1;
        while (open < source_.length && (source_[open] == ' ' || source_[open] == '\t')) ++open;
        if (open == source_.length || source_[open] != '(') return 0;
        if (open != end + 1) {
            auto error = new ParseError("Expected ( after =");
            error.locate(source_, end + 1);
            throw error;
        }
        return open;
    }

    private bool atInitializerKey() {
        if (current_.kind != TokenKind.leftBracket) return false;
        size_t end;
        try { end = substitutionClose(source_, current_.offset, '[', ']') + 1; }
        catch (YshError) { return false; }
        return end < source_.length && (source_[end] == '=' || source_[end .. $].startsWith("+="));
    }

    private static bool splitTempBinding(string word,
            out string name, out string value, bool* append = null) {
        auto equal = word.indexOf('=');
        if (equal <= 0) {
            return false;
        }

        name = word[0 .. cast(size_t)equal];
        if (append !is null) {
            *append = name[$ - 1] == '+';
            if (*append) name = name[0 .. $ - 1];
        }
        if (!isShellVariableName(name)) return false;

        value = word[cast(size_t)equal + 1 .. $];
        return true;
    }

    private static bool isShellVariableName(string name) {
        if (!name.length || !asciiIdentifierStart(name[0])) return false;
        foreach (ch; name[1 .. $]) if (!asciiIdentifierContinue(ch)) return false;
        return true;
    }

    private static string shellQuotedAlias(string value) {
        string quoted = "'";
        foreach (character; value) {
            if (character == '\'') {
                quoted ~= "'\\''";
            } else {
                quoted ~= character;
            }
        }
        return quoted ~ "'";
    }

    /// Translate the conventional alias/unalias builtin surface used by
    /// Grease's current spec, retaining definitions in shell parser state.
    private void parseAlias(Memory mem) {
        advance(); // alias
        string[] operands;
        while (!isEndStatement(current_.kind)) {
            operands ~= readCommandWord(mem);
        }

        runAlias(operands, mem);
    }

    private void runAlias(string[] operands, Memory mem) {

        if (operands.length == 0 ||
                (operands.length == 1 && operands[0] == "--")) {
            auto names = mem.aliases.keys;
            sort(names);
            foreach (name; names) {
                mem.outputFile.write("alias ", name, "=",
                    shellQuotedAlias(mem.aliases[name]), "\n");
            }
            mem.lastStatus = 0;
            return;
        }

        int status;
        foreach (word; operands) {
            if (word == "--") {
                continue;
            }
            auto equal = word.indexOf('=');
            if (equal >= 0) {
                if (equal == 0) {
                    mem.errorFile.write("alias: empty alias name\n");
                    status = 2;
                } else {
                    mem.aliases[word[0 .. cast(size_t)equal]] =
                        word[cast(size_t)equal + 1 .. $];
                }
                continue;
            }

            auto known = word in mem.aliases;
            if (known is null) {
                mem.errorFile.write("alias: ", word, ": not found\n");
                if (status == 0) {
                    status = 1;
                }
            } else {
                mem.outputFile.write("alias ", word, "=",
                    shellQuotedAlias(*known), "\n");
            }
        }
        mem.lastStatus = status;
    }

    private void parseUnalias(Memory mem) {
        advance(); // unalias
        string[] operands;
        while (!isEndStatement(current_.kind)) {
            operands ~= readCommandWord(mem);
        }
        runUnalias(operands, mem);
    }

    private void runUnalias(string[] operands, Memory mem) {
        if (operands.length == 0) {
            mem.errorFile.write("unalias: requires at least one name\n");
            mem.lastStatus = 2;
            return;
        }

        int status;
        bool clearAll;
        foreach (word; operands) {
            if (word == "--") {
                continue;
            }
            if (word == "-a") {
                clearAll = true;
                continue;
            }
            if (!mem.aliases.remove(word)) {
                mem.errorFile.write("unalias: ", word, ": not found\n");
                status = 1;
            }
        }
        if (clearAll) {
            mem.aliases = null;
        }
        mem.lastStatus = status;
    }

    private void parseCommandInvocation(Memory mem) {
        const start = current_.offset;
        try { prepareCommandInvocation(mem)(); }
        catch (WordExpansionFailure error) { failWordExpansion(mem, error, start); }
    }

    private void failWordExpansion(Memory mem, WordExpansionFailure error, size_t start = size_t.max) {
        mem.diagnostic(error.msg);
        mem.lastStatus = error.status;
        // An array expansion can fail inside parentheses. Recover using
        // the whole statement so its closing delimiter is still balanced.
        if (start != size_t.max && start != current_.offset) moveTo(start);
        consumeStatement();
    }

    // Scan the subscript before looking for the assignment operator. An
    // equals sign in an index is part of the arithmetic expression.
    private size_t indexedBindingEnd() {
        if (current_.kind != TokenKind.name || !isShellVariableName(current_.text)) return 0;
        auto open = current_.offset + current_.text.length;
        if (open >= source_.length || source_[open] != '[') return 0;
        size_t close;
        try { close = substitutionClose(source_, open, '[', ']'); }
        catch (YshError) { return 0; }
        auto equal = close + 1;
        if (equal < source_.length && source_[equal] == '+') ++equal;
        if (equal >= source_.length || source_[equal] != '=') return 0;
        auto index = source_[open + 1 .. close];
        if (!index.strip().length) throw new ParseError("Shell array index cannot be empty");
        parseShellArithmetic(index, parserOptions_);
        auto rhs = equal + 1;
        // Only scan here. Expansion runs once, after earlier assignments.
        auto syntax = new ProgramParser(source_[rhs .. $], true, returnMode_, true,
            parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
        if (!syntax.current_.offset && syntax.current_.kind == TokenKind.leftParen)
            throw new ParseError("Unexpected left paren after array subscript");
        if (!syntax.current_.offset && !isEndStatement(syntax.current_.kind))
            syntax.readScalarWord(null, false, false, false, null, false, null, TildeMode.assignment);
        return rhs + syntax.current_.offset;
    }

    private string[] collectTempBindingSources() {
        string[] bindings;
        size_t arrayBinding = size_t.max;
        while (current_.kind == TokenKind.name) {
            auto endName = current_.offset + current_.text.length;
            if (auto end = indexedBindingEnd()) {
                if (arrayBinding == size_t.max) arrayBinding = current_.offset;
                bindings ~= source_[current_.offset .. end];
                moveTo(end);
                continue;
            }
            if (endName >= source_.length || source_[endName] != '=') break;
            string name, value;
            if (!splitTempBinding(current_.text ~ "=", name, value)) break;
            auto begin = current_.offset;
            if (auto open = shellArrayInitializerOpen()) {
                if (arrayBinding == size_t.max) arrayBinding = begin;
                auto array = new ProgramParser(source_[begin .. $], true, returnMode_, true,
                    parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
                array.moveTo(open - begin);
                array.readShellArrayElements(null);
                auto end = begin + array.current_.offset;
                bindings ~= source_[begin .. end];
                moveTo(end);
                continue;
            }
            auto syntax = new ProgramParser(source_[begin .. $], true, returnMode_, true,
                parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_, true, ParameterWordMode.none, false,
                null, hereDocumentPolicy_);
            syntax.readCommandWord(null, true);
            auto end = begin + syntax.current_.offset;
            bindings ~= source_[begin .. end];
            moveTo(end);
        }
        if (!isEndStatement(current_.kind) && arrayBinding != size_t.max)
            rejectArrayBinding(arrayBinding);
        return bindings;
    }

    private string[string] evaluateTempBinding(string source, Memory mem) {
        auto parser = new ProgramParser(source, false, returnMode_, true,
            parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
        auto words = parser.readCommandWord(mem, true);
        string name, value;
        if (words.length != 1 || !splitTempBinding(words[0], name, value))
            throw new FatalRuntimeError("environment binding must expand to one assignment word");
        return [name : value];
    }

    private void delegate() prepareAssignmentOnly(string[] bindingSources, Memory mem) {
        return () {
            auto subEpoch = mem.commandSubEpoch;
            foreach (source; bindingSources) {
                auto rhs = source.indexOf('=') + 1;
                if ((rhs < source.length && source[rhs] == '(') || source[0 .. rhs].indexOf('[') >= 0) {
                    auto array = new ProgramParser(source, false, returnMode_, true,
                        parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
                    array.tryRetainedAssignment(mem);
                    continue;
                }
                foreach (name, text; evaluateTempBinding(source, mem)) {
                    mem.setShellVar(name, Value.str(text), mem.options.get("allexport"));
                    mem.trace.assignment(name, "=", Value.str(text), mem);
                }
            }
            mem.lastStatus = mem.commandSubEpoch != subEpoch ? mem.commandSubLastStatus : 0;
        };
    }

    private static size_t assignmentBuiltinIndex(string[] argv) {
        size_t index;
        while (index < argv.length && (argv[index] == "builtin" || argv[index] == "command")) ++index;
        return index < argv.length && builtinKind(argv[index]) == BuiltinKind.assignment ? index : size_t.max;
    }

    private static bool assignmentBuiltinInvocation(string[] argv) {
        return assignmentBuiltinIndex(argv) != size_t.max;
    }

    /// A simple command owns one expanded argv and one typed-value packet.
    /// Its caller may install redirects between preparation and dispatch.
    private void delegate() prepareCommandInvocation(Memory mem) {
        auto commandLocation = mem.currentCommandLocation;
        auto invocationStart = current_.offset;
        auto subEpoch = mem.commandSubEpoch;
        auto firstWord = new ProgramParser(source_[current_.offset .. $], true,
            returnMode_, true, parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
        auto staticParts = firstWord.readCommandWord(null, true, WordUse.command);
        bool attributeBlock = firstWord.lastWordStatic_ && staticParts.length == 1 &&
            attributeCommandName(staticParts[0]);
        if (hasLeadingAtWord()) firstWord.parseCommandWords(false, attributeBlock);
        auto bindingSources = collectTempBindingSources();
        if (isEndStatement(current_.kind)) return prepareAssignmentOnly(bindingSources, mem);
        auto nameToken = current_;
        auto commandNameParts = readCommandWord(mem, true, WordUse.command);
        while (!commandNameParts.length && !isEndStatement(current_.kind)) {
            nameToken = current_;
            commandNameParts = readCommandWord(mem, true, WordUse.command);
        }
        if (!commandNameParts.length) {
            mem.lastArgument = "";
            if (mem.options.get("strict_argv"))
                throw new FatalRuntimeError("Command evaluated to an empty argv array");
            if (bindingSources.length) return prepareAssignmentOnly(bindingSources, mem);
            auto status = mem.commandSubEpoch != subEpoch ? mem.commandSubLastStatus : 0;
            return () { mem.lastStatus = status; };
        }
        auto commandName = commandNameParts[0];
        if (nameToken.offset != invocationStart)
            commandLocation = mem.sourcePosition(source_, nameToken.offset, debugWordLength(source_, nameToken));

        const forwarding = commandName == "runproc" || commandName == "invoke" ||
            commandName == "builtin" || commandName == "command" || commandName == "boolstatus";
        Token[] forwardedWords;
        if (forwarding) foreach (unused; commandNameParts) forwardedWords ~= nameToken;

        string[][] pipeline;
        string[] argv = commandNameParts;
        Value[size_t] arrayValues;
        string[size_t] tracedInitializers;
        SourcePosition[size_t] unsetPositions;
        import yshd.expr : ParsedArguments, EvaluatedArguments;
        ParsedArguments typedArguments;
        size_t typedOffset;
        string blockSource;
        size_t blockOpen, blockClose;
        bool hasBlock;
        Token firstOperand;
        bool hasOperand;

        while (!isEndStatement(current_.kind)) {
            if (auto initializer = shellArrayInitializerOpen()) {
                auto builtinIndex = assignmentBuiltinIndex(argv);
                if (builtinIndex == size_t.max)
                    throw new FatalRuntimeError("Unexpected associative array literal");
                const builtin = argv[builtinIndex];
                if (builtin != "readonly" && builtin != "export" && builtin != "typeset" &&
                        builtin != "local" && builtin != "declare")
                    throw new UsageError("Array initializer needs a supported declaration or assignment builtin");
                auto name = current_.text;
                auto cell = mem.getShellAssignmentCell(name);
                bool associative = cell !is null && cell.value.kind == ValueKind.bashAssocValue;
                if (builtin != "export") {
                    import yshd.assignment_builtins : readonlyArrayKind;
                    auto kind = readonlyArrayKind(argv[builtinIndex + 1 .. $]);
                    if (kind != ValueKind.nullValue) associative = kind == ValueKind.bashAssocValue;
                }
                moveTo(initializer);
                auto elements = new YshDict();
                auto captures = AssignmentCaptureScope(mem);
                auto items = readShellArrayElements(mem);
                if (mem.options.get("xtrace"))
                    tracedInitializers[argv.length - builtinIndex - 1] =
                        mem.trace.initializerText(name, source_[initializer - 2] == '+', items);
                // Stage the assignment until the builtin validates the operand.
                if (source_[initializer - 2] == '+' && cell !is null && !cell.shellUndefined) {
                    if (cell.value.kind == ValueKind.stringValue) {
                        if (mem.options.get("strict_array"))
                            throw new FatalRuntimeError("Can't convert Str to shell array (strict_array)");
                        elements.set("0", cell.value);
                    } else if (cell.value.kind == ValueKind.bashArrayValue ||
                            cell.value.kind == ValueKind.bashAssocValue) {
                        auto prior = cell.value.shellContainer;
                        foreach (key; prior.keys()) elements.set(key, prior.get(key));
                    } else throw new FatalRuntimeError("Cannot use shell assignment on " ~ kindName(cell.value));
                }
                initializeShellArray(mem, associative, elements, items);
                arrayValues[argv.length] = Value.shellArray(elements, associative);
                argv ~= name ~ "=";
                continue;
            }
            if (current_.kind == TokenKind.leftBrace && (typedArguments !is null || !compactBraceArgument())) {
                hasBlock = true;
                blockOpen = current_.offset;
                blockSource = collectBlock();
                blockClose = lastBlockEnd_ - 1;
                parseBlockArgument(blockSource, attributeBlock);
                if (!isEndStatement(current_.kind)) throw new ParseError("Unexpected words after block argument");
                break;
            }
            if (atTypedArguments()) {
                if (typedArguments !is null || pipeline.length)
                    throw new ParseError("Unexpected typed argument list");
                typedOffset = current_.offset;
                typedArguments = parseCommandArguments();
                if (current_.kind == TokenKind.leftBrace) continue;
                if (!isEndStatement(current_.kind)) throw new ParseError("Unexpected words after typed arguments");
                break;
            }
            if (current_.kind == TokenKind.pipe) {
                pipeline ~= argv;
                argv = [];
                advance();
                if (isEndStatement(current_.kind) ||
                        current_.kind == TokenKind.pipe) {
                    throw new YshError("expected command after '|'");
                }
                auto nextName = readCommandWord(mem, false, WordUse.command);
                if (nextName.length != 1) {
                    throw new YshError(
                        "pipeline command name cannot be a list splice");
                }
                argv ~= nextName[0];
                continue;
            }
            auto wordToken = current_;
            auto use = assignmentBuiltinInvocation(argv) ? WordUse.assignmentBuiltin : WordUse.argument;
            auto words = readCommandWord(mem, false, use);
            if (words.length && !hasOperand) {
                firstOperand = wordToken;
                hasOperand = true;
            }
            if (forwarding) foreach (unused; words) forwardedWords ~= wordToken;
            if (commandName == "unset" || (forwarding && argv[$ - 1] == "unset") || unsetPositions.length) {
                auto site = mem.sourcePosition(source_, wordToken.offset, debugWordLength(source_, wordToken));
                foreach (i, unused; words) unsetPositions[argv.length + i] = site;
            }
            argv ~= words;
        }

        bool assignmentBuiltin = assignmentBuiltinInvocation(argv);
        const preparedArgc = argv.length;
        if (assignmentBuiltin && hasBlock)
            throw new FatalRuntimeError("ShAssignment builtins don't accept blocks");
        // _DoSimple updates $_ after every word has been expanded and before
        // typed arguments, redirects and prefix bindings are evaluated.
        if (!assignmentBuiltin) mem.lastArgument = argv[$ - 1];
        auto arguments = typedArguments is null ? EvaluatedArguments.init : typedArguments.eval(mem);
        if (hasBlock) {
            if (arguments.hasBlock) throw new FatalRuntimeError("Can't accept both block expression and block literal");
            arguments.hasBlock = true;
            auto command = new YshCommand(blockSource, mem, attributeBlock, multiline_, &spliceSyntax_, hereDocumentPolicy_);
            command.retainLiteralSource(mem.sourcePosition(source_, blockOpen), source_[blockOpen + 1 .. blockClose]);
            arguments.block = Value.closure(ValueKind.commandValue, command);
        }
        EvaluatedArguments evalArguments() { return arguments; }

        return () {
        auto savedLocation = mem.currentCommandLocation;
        auto savedOperandLocation = mem.firstCommandOperandLocation;
        mem.currentCommandLocation = commandLocation;
        mem.firstCommandOperandLocation = SourcePosition.init;
        if (hasOperand && (commandName == "eval" || hasProcedure(commandName, mem)))
            mem.firstCommandOperandLocation = mem.sourcePosition(source_, firstOperand.offset,
                debugWordLength(source_, firstOperand));
        scope (exit) {
            mem.currentCommandLocation = savedLocation;
            mem.firstCommandOperandLocation = savedOperandLocation;
        }
        size_t forwardedStart;
        void selectForwardedWord(size_t index) {
            forwardedStart += index;
            const token = forwardedWords[forwardedStart];
            mem.currentCommandLocation = mem.sourcePosition(source_, token.offset, debugWordLength(source_, token));
            mem.firstCommandOperandLocation = SourcePosition.init;
            if (forwardedStart + 1 == forwardedWords.length) return;
            const operand = forwardedWords[forwardedStart + 1];
            mem.firstCommandOperandLocation = mem.sourcePosition(source_, operand.offset, debugWordLength(source_, operand));
        }
        bool temporaryEnvironment;
        bool temporaryFrame;
        scope (exit) {
            if (temporaryFrame) mem.popFrame();
            if (temporaryEnvironment) mem.popEnvironment();
        }
        if (bindingSources.length) {
            if (mem.options.get("env_obj")) {
                auto bindings = new YshDict();
                // _EvalTempEnv evaluates sequential bindings in an enclosed
                // frame, then exposes only their ENV overlay to the command.
                {
                    mem.pushEnclosed(mem.currentFrame);
                    scope (exit) mem.popFrame();
                    foreach (source; bindingSources) foreach (name, text; evaluateTempBinding(source, mem)) {
                        mem.declareLocal(name, Value.str(text));
                        bindings.set(name, Value.str(text));
                    }
                }
                mem.pushEnvironment(bindings);
                temporaryEnvironment = true;
            } else {
                auto kind = builtinKind(argv[0]);
                bool persists = kind == BuiltinKind.assignment ||
                    (kind == BuiltinKind.special && argv[0] != "exec");
                if (persists && mem.options.get("strict_env_binding"))
                    throw new FatalRuntimeError("Special builtins can't have prefix bindings (OILS-ERR-302)");
                if (!persists) {
                    mem.pushFrame(new Frame());
                    temporaryFrame = true;
                }
                foreach (source; bindingSources) foreach (name, text; evaluateTempBinding(source, mem)) {
                    if (persists) mem.setVar(name, Value.str(text));
                    else {
                        mem.declareLocal(name, Value.str(text));
                        mem.findLocal(name).exported = true;
                    }
                }
            }
        }
        if (pipeline.length == 0) {
            if (assignmentBuiltin) {
                auto index = assignmentBuiltinIndex(argv);
                mem.trace.assignmentBuiltin(argv[0 .. index + 1].join(" "), argv[index + 1 .. $], mem,
                    tracedInitializers);
            } else mem.trace.simpleCommand(argv, mem);
            bool builtinOnly, skipProcedures, useDefaultPath;
            size_t boolStatusTarget = size_t.max;
            scope (success) {
                if (boolStatusTarget != size_t.max && mem.lastStatus != 0 && mem.lastStatus != 1) {
                    auto error = new FatalRuntimeError(
                        format("boolstatus expected status 0 or 1, got %s", mem.lastStatus), mem.lastStatus);
                    auto token = forwardedWords[boolStatusTarget];
                    error.locate(source_, token.offset, debugWordLength(source_, token));
                    throw error;
                }
            }
            // Prefixes operate on this already-expanded argv. Never turn words
            // back into source or evaluate a typed argument a second time.
            while (argv.length) {
                if (!assignmentBuiltin && !skipProcedures && builtinKind(argv[0]) != BuiltinKind.special) {
                    import yshd.func_proc : invokeProcedure;
                    if (hasProcedure(argv[0], mem) &&
                            invokeProcedure(mem.getCell(argv[0]).value, argv[1 .. $], mem, evalArguments(), argv[0])) return;
                    if (auto functionValue = mem.builtins.shellFunctions.find(argv[0])) {
                        (cast(YshProc)functionValue.callableValue).invoke(argv[1 .. $], mem, evalArguments());
                        return;
                    }
                }
                bool hayName = !builtinOnly && mem.resolvesHayNode(argv[0]);
                bool runningHay = mem.runningHay;
                if (hayName || (!mem.pureEvaluation &&
                        (argv[0] == "haynode" || (!runningHay && argv[0] == "hay")))) {
                    auto hay = mem.hayState();
                    try {
                        if (hayName) mem.lastStatus = hay.runNode(mem, argv, arguments);
                        else if (argv[0] == "haynode") mem.lastStatus = hay.runNode(mem, argv[1 .. $], arguments, true);
                        else mem.lastStatus = hay.run(mem, argv[1 .. $], arguments);
                    } catch (UsageError error) {
                        mem.diagnostic("ysh-d: " ~ error.msg);
                        mem.lastStatus = 2;
                    }
                    return;
                }
                if (mem.pureEvaluation) {
                    mem.lastStatus = mem.rejectPureCommand(argv[0]);
                    return;
                }
                if (runningHay && builtinKind(argv[0]) != BuiltinKind.special &&
                        argv[0] != "use" && argv[0] != "echo" && argv[0] != "write") {
                    mem.diagnostic("ysh-d: Unknown command '" ~ argv[0] ~ "' while running hay");
                    mem.lastStatus = 127;
                    return;
                }
                if (argv[0] == "boolstatus") {
                    auto start = argv.length > 1 && argv[1] == "--" ? 2 : 1;
                    string usage;
                    if (typedArguments !is null || hasBlock) usage = "got unexpected typed args";
                    else if (start == argv.length) usage = "expected a command to run";
                    else if (start == 1 && argv[start].length > 1 && argv[start][0] == '-')
                        usage = "doesn't accept flag " ~ argv[start][0 .. 2];
                    mem.trace.builtin(argv, mem);
                    if (usage.length) {
                        mem.errorFile.writeln("boolstatus: ", usage);
                        mem.lastStatus = 2;
                        return;
                    }
                    selectForwardedWord(start);
                    boolStatusTarget = forwardedStart;
                    argv = argv[start .. $];
                    if (builtinKind(argv[0]) == BuiltinKind.assignment) {
                        mem.errorFile.writeln("Simple command can't run assignment builtin");
                        mem.lastStatus = 1;
                        return;
                    }
                    builtinOnly = false;
                    skipProcedures = false;
                    useDefaultPath = false;
                    continue;
                }
                if (argv[0] == "runproc") {
                    size_t start = argv.length > 1 && argv[1] == "--" ? 2 : 1;
                    if (start == argv.length) { mem.errorFile.writeln("runproc requires a command"); mem.lastStatus = 2; return; }
                    auto name = argv[start];
                    if (start == 1 && name.length > 1 && name[0] == '-') {
                        mem.errorFile.writeln("runproc: invalid flag ", name);
                        mem.lastStatus = 2;
                        return;
                    }
                    import yshd.func_proc : invokeProcedure;
                    selectForwardedWord(start);
                    auto arguments = argv[start + 1 .. $];
                    if (hasProcedure(name, mem) &&
                            invokeProcedure(mem.getCell(name).value, arguments, mem, evalArguments(), name)) return;
                    if (auto functionValue = mem.builtins.shellFunctions.find(name)) {
                        (cast(YshProc)functionValue.callableValue).invoke(arguments, mem, evalArguments());
                        return;
                    }
                    mem.errorFile.writeln("runproc: no invokable named ", name);
                    mem.lastStatus = 1;
                    return;
                }
                if (argv[0] == "invoke") {
                    size_t start = 1;
                    bool procedures, functions, builtins, external, show;
                    for (; start < argv.length; ++start) {
                        auto word = argv[start];
                        if (word == "--") { ++start; break; }
                        if (word.length < 2 || word[0] != '-') break;
                        if (word == "--proc") procedures = true;
                        else if (word == "--sh-func") functions = true;
                        else if (word == "--builtin") builtins = true;
                        else if (word == "--extern") external = true;
                        else if (word == "--show") show = true;
                        else { mem.errorFile.writeln("invoke: invalid flag ", word); mem.lastStatus = 2; return; }
                    }
                    if (start == argv.length) { mem.errorFile.writeln("invoke requires a command"); mem.lastStatus = 2; return; }
                    if (show) {
                        if (typedArguments !is null || hasBlock) { mem.lastStatus = 2; return; }
                        runInvokeShow(argv[start .. $], mem); return;
                    }
                    if (!(procedures || functions || builtins || external)) {
                        mem.errorFile.writeln("invoke requires a lookup flag"); mem.lastStatus = 2; return;
                    }
                    auto name = argv[start];
                    if (procedures && hasProcedure(name, mem)) {
                        import yshd.func_proc : invokeProcedure;
                        selectForwardedWord(start);
                        invokeProcedure(mem.getCell(name).value, argv[start + 1 .. $], mem, evalArguments()); return;
                    }
                    if (functions) if (auto functionValue = mem.builtins.shellFunctions.find(name)) {
                        selectForwardedWord(start);
                        (cast(YshProc)functionValue.callableValue).invoke(argv[start + 1 .. $], mem, evalArguments()); return;
                    }
                    auto kind = builtinKind(name);
                    if (builtins && kind != BuiltinKind.none && kind != BuiltinKind.assignment) {
                        selectForwardedWord(start);
                        argv = argv[start .. $]; builtinOnly = true; skipProcedures = true; continue;
                    }
                    if (external) {
                        if (typedArguments !is null || hasBlock) { mem.lastStatus = 2; return; }
                        mem.lastStatus = runExternal(argv[start .. $], mem); return;
                    }
                    mem.errorFile.writeln("invoke: command not found: ", name); mem.lastStatus = 127; return;
                }
                if (argv[0] != "builtin" && argv[0] != "command") break;
                auto prefix = argv[0];
                size_t index = 1;
                bool query, verbose;
                if (prefix == "command") {
                    while (index < argv.length) {
                        auto word = argv[index];
                        if (word == "--") { ++index; break; }
                        if (word.length < 2 || word[0] != '-') break;
                        foreach (flag; word[1 .. $]) {
                            if (flag == 'p') useDefaultPath = true;
                            else if (flag == 'v') { query = true; verbose = false; }
                            else if (flag == 'V') { query = true; verbose = true; }
                            else { mem.errorFile.writeln("command: invalid flag ", word); mem.lastStatus = 2; return; }
                        }
                        ++index;
                    }
                    if (query) {
                        if (typedArguments !is null || hasBlock) { mem.lastStatus = 2; return; }
                        mem.lastStatus = 0;
                        foreach (name; argv[index .. $]) {
                            auto resolutions = resolveCommand(name, mem, false);
                            if (!resolutions.length) {
                                mem.errorFile.writeln(name, ": not found"); mem.lastStatus = 1;
                            } else if (verbose) printResolution(resolutions[0], mem);
                            else mem.outputFile.writeln(resolutions[0].kind == "file" ? resolutions[0].detail : name);
                        }
                        return;
                    }
                    skipProcedures = true;
                    builtinOnly = false;
                } else {
                    if (index < argv.length && argv[index] == "--") ++index;
                    else if (index < argv.length && argv[index].length > 1 && argv[index][0] == '-') {
                        mem.errorFile.writeln("builtin: invalid flag ", argv[index]); mem.lastStatus = 2; return;
                    }
                    skipProcedures = true;
                    builtinOnly = true;
                }
                argv = argv[index .. $];
                if (!argv.length) { mem.lastStatus = 0; return; }
                selectForwardedWord(index);
                auto targetKind = builtinKind(argv[0]);
                if (!assignmentBuiltin && targetKind == BuiltinKind.assignment) {
                    mem.errorFile.writeln("Simple command can't run assignment builtin");
                    mem.lastStatus = 1;
                    return;
                }
                if (builtinOnly && targetKind == BuiltinKind.none) {
                    mem.errorFile.writeln("builtin: '", argv[0], "' isn't a shell builtin"); mem.lastStatus = 1; return;
                }
            }
            commandName = argv[0];
            auto selectedBuiltin = builtinKind(commandName);
            // core/executor.py rewrites flag-free cat in noninteractive YSH
            // into a streaming builtin, so SIGPIPE belongs to this stage.
            bool inlineCat = commandName == "cat" && !builtinOnly &&
                mem.options.get("rewrite_extern") && mem.options.get("ysh_rewrite_extern") &&
                !mem.options.get("interactive");
            if (inlineCat) foreach (word; argv[1 .. $]) {
                if (word.startsWith("-") && word != "-" && word != "--") {
                    inlineCat = false;
                    break;
                }
            }
            // core/vm.py:_RunBuiltinProc flushes stdout after each builtin.
            // This must happen before a later command can terminate by signal.
            bool reportFlushError = true;
            scope (exit) if (selectedBuiltin != BuiltinKind.none)
                flushBuiltinOutput(mem, commandName, reportFlushError);
            // The reference collects stdout errors while unwinding, but only
            // reports them after a normal return from the builtin body.
            scope (failure) reportFlushError = false;
            if (selectedBuiltin != BuiltinKind.none &&
                    (selectedBuiltin != BuiltinKind.privateBuiltin || builtinOnly || inlineCat))
                mem.trace.builtin(argv, mem);
            try {
                auto words = argv[1 .. $];
                switch (commandName) {
                case "pp":
                    auto location = typedArguments is null ? SourcePosition.init : mem.sourcePosition(source_, typedOffset);
                    runPrettyPrint(words, evalArguments(), location, mem);
                    return;
                case "hash":
                    evalArguments();
                    if (typedArguments !is null || hasBlock) throw new UsageError("got unexpected typed args");
                    import yshd.hash : runHash;
                    mem.lastStatus = runHash(words, mem);
                    return;
                case "help":
                    evalArguments();
                    if (typedArguments !is null || hasBlock) throw new UsageError("got unexpected typed args");
                    mem.lastStatus = mem.helpBuiltin.run(words, mem);
                    return;
                case "fc":
                    evalArguments();
                    if (typedArguments !is null || hasBlock) throw new UsageError("fc: got unexpected typed args");
                    import yshd.fc : runFc;
                    mem.lastStatus = runFc(words, mem);
                    return;
                case "history":
                    evalArguments();
                    if (typedArguments !is null || hasBlock) throw new UsageError("history: got unexpected typed arguments");
                    auto historyPath = mem.options.get("interactive") ? mem.historyPath() : null;
                    mem.lastStatus = mem.history.run(words, historyPath, mem.outputFile, mem.errorFile);
                    return;
                case "getopts":
                    // GetOpts.Run ignores supplied typed values and blocks
                    // after their normal eager/lazy argument evaluation.
                    evalArguments();
                    import yshd.getopts : runGetOpts;
                    mem.lastStatus = runGetOpts(words, mem);
                    return;
                case "compgen":
                    evalArguments();
                    mem.lastStatus = runCompgen(words, mem);
                    return;
                case "compexport":
                    evalArguments();
                    mem.lastStatus = runCompexport(words, mem);
                    return;
                case "complete":
                    evalArguments();
                    mem.lastStatus = registerCompletion(words, mem);
                    return;
                case "compopt":
                    evalArguments();
                    mem.lastStatus = setCompletionOptions(words, mem);
                    return;
                case "compadjust":
                    evalArguments();
                    mem.lastStatus = adjustCompletion(words, mem);
                    return;
                case "shift":
                    // The retained special builtin ignores supplied typed
                    // arguments and blocks after normal argument evaluation.
                    evalArguments();
                    import yshd.shift : runShift;
                    mem.lastStatus = runShift(words, mem);
                    return;
                case "bind":
                    evalArguments();
                    if (typedArguments !is null || hasBlock) throw new UsageError("bind: got unexpected typed args");
                    import yshd.bind : runBind;
                    mem.lastStatus = runBind(words, mem);
                    return;
                case "kill":
                    evalArguments();
                    import yshd.kill_builtin : runKill;
                    mem.lastStatus = runKill(words, mem, typedArguments !is null || hasBlock);
                    return;
                case "umask":
                    evalArguments();
                    if (typedArguments !is null || hasBlock) throw new UsageError("umask does not accept typed arguments");
                    import yshd.umask : runUmask;
                    mem.lastStatus = runUmask(words, mem);
                    return;
                case "times":
                    // Times ignores arguments after normal eager/lazy typed
                    // argument evaluation. A supplied block is never run.
                    evalArguments();
                    import yshd.timing : printProcessTimes;
                    printProcessTimes(mem.outputFile);
                    mem.lastStatus = 0;
                    return;
                case "ulimit":
                    if (typedArguments !is null || hasBlock) throw new UsageError("ulimit does not accept typed arguments");
                    import yshd.ulimit : runUlimit;
                    mem.lastStatus = runUlimit(words, mem);
                    return;
                case "exec":
                    if (typedArguments !is null || hasBlock) throw new UsageError("exec does not accept typed arguments");
                    size_t start;
                    bool hasArgumentZero;
                    string argumentZero;
                    while (start < words.length) {
                        auto word = words[start];
                        if (word == "--") { ++start; break; }
                        if (word.length < 2 || word[0] != '-') break;
                        if (word == "-a") {
                            if (++start == words.length) throw new UsageError("exec -a requires an argument");
                            argumentZero = words[start++];
                        } else if (word.startsWith("-a")) {
                            argumentZero = word[2 .. $];
                            ++start;
                        } else throw new UsageError("exec: invalid flag " ~ word);
                        hasArgumentZero = true;
                    }
                    if (start == words.length) {
                        if (redirectionOwner_ !is null) {
                            if (mem.processSubstitutions.hasChildren())
                                throw new UsageError("exec without a command cannot retain a process substitution");
                            redirectionOwner_.makePermanent();
                        }
                        mem.lastStatus = 0;
                        return;
                    }
                    execExternal(words[start .. $], mem, hasArgumentZero, argumentZero);
                    assert(0);
                case "read": runRead(words, arguments, typedArguments !is null, hasBlock, mem); return;
                case "mapfile": case "readarray":
                    if (typedArguments !is null || hasBlock) throw new UsageError(commandName ~ " does not accept typed arguments");
                    import yshd.read_builtin : runMapfileBuiltin;
                    runMapfileBuiltin(words, mem);
                    return;
                case "declare": case "typeset": case "local":
                    if (typedArguments !is null || hasBlock) throw new UsageError("got unexpected typed args");
                    runShellDeclarations(commandName, words, mem, ShellDeclarationFlags.init,
                        true, arrayValues, preparedArgc - words.length);
                    return;
                case "export": case "readonly": case "unset":
                    if (typedArguments !is null || hasBlock) throw new UsageError(commandName ~ " does not accept typed arguments");
                    import yshd.assignment_builtins : runAssignmentBuiltin;
                    mem.lastStatus = runAssignmentBuiltin(commandName, words, mem, arrayValues,
                        preparedArgc - words.length, unsetPositions);
                    return;
                case "printf":
                    if (typedArguments !is null || hasBlock) throw new UsageError("printf does not accept typed arguments");
                    import yshd.printf_osh : runPrintf;
                    mem.lastStatus = runPrintf(words, mem);
                    return;
                case "cat": case "rm": case "sleep":
                    if (!builtinOnly && !inlineCat) break;
                    if (typedArguments !is null || hasBlock) throw new UsageError(commandName ~ " does not accept typed arguments");
                    import yshd.private_builtins : runPrivateBuiltin;
                    mem.lastStatus = runPrivateBuiltin(commandName, words, mem);
                    return;
                case "cd": case "chdir":
                    auto arguments = evalArguments();
                    if (arguments.positional.length || (arguments.named !is null && arguments.named.length))
                        throw new YshTypeError("cd accepts only a block typed argument");
                    if (arguments.hasBlock && arguments.block.kind != ValueKind.commandValue)
                        throw new YshTypeError("cd block should be Command");
                    auto block = arguments.hasBlock ? cast(YshCommand)arguments.block.callableValue : null;
                    runCd(words, block, mem);
                    return;
                case "shopt":
                    auto arguments = evalArguments();
                    if (arguments.positional.length || (arguments.named !is null && arguments.named.length))
                        throw new YshTypeError("shopt accepts only a block typed argument");
                    if (arguments.hasBlock && arguments.block.kind != ValueKind.commandValue)
                        throw new YshTypeError("shopt block should be Command");
                    auto block = arguments.hasBlock ? cast(YshCommand)arguments.block.callableValue : null;
                    runShopt(words, block !is null, block is null ? "" : block.source, mem,
                        block !is null && block.multiline, block is null ? null : &block.spliceSyntax);
                    return;
                case "break": case "continue": case "return": case "exit":
                    if (typedArguments !is null || hasBlock) throw new UsageError(commandName ~ " does not accept typed arguments");
                    if (mem.options.get("strict_control_flow"))
                        throw new FatalRuntimeError("Control flow '" ~ commandName ~ "' must be static in YSH (strict_control_flow)");
                    // OSH's dynamic control builtin consumes only its first word.
                    auto operand = words.length ? words[0 .. 1] : words;
                    runShellControl(commandName, operand, mem, mem.currentCommandLocation);
                    return;
                case "write":
                    if (arguments.hasBlock || arguments.positional.length ||
                            (typedArguments !is null && (source_[typedOffset] == '[' || !arguments.named.length)))
                        throw new UsageError("write expects only eager named options after its words");
                    runWrite(words, arguments.named, mem);
                    return;
                case "true": case "false": case ":": case "echo":
                case "set": case "alias": case "unalias": case "source": case ".": case "eval": case "type":
                    if (typedArguments !is null) {
                        reportFlushError = false;
                        mem.diagnostic(formatSourceDiagnostic(mem.sourcePosition(source_, typedOffset),
                            "'" ~ commandName ~ "' got unexpected typed args"));
                        mem.lastStatus = 2;
                        return;
                    }
                    if (hasBlock) throw new UsageError(commandName ~ " does not accept typed arguments");
                    switch (commandName) {
                    case "true": case ":": mem.lastStatus = 0; break;
                    case "false": mem.lastStatus = 1; break;
                    case "echo": runEcho(words, mem); break;
                    case "set": runSet(words, mem); break;
                    case "alias": runAlias(words, mem); break;
                    case "unalias": runUnalias(words, mem); break;
                    case "source": case ".": runSource(words, mem); break;
                    case "eval": runEval(words, mem); break;
                    case "type": runType(words, mem); break;
                    default: assert(0);
                    }
                    return;
                default: break;
                }
            } catch (UsageError error) {
                reportFlushError = false;
                mem.writeDiagnostic("ysh-d: " ~ error.msg); mem.lastStatus = 2; return;
            } catch (ClosedDescriptorError error) {
                reportFlushError = false;
                mem.writeDiagnostic("ysh-d: " ~ commandName ~ " builtin I/O error: " ~ error.msg);
                mem.lastStatus = 1; return;
            } catch (ErrnoException error) {
                reportFlushError = false;
                mem.writeDiagnostic("ysh-d: " ~ commandName ~ " builtin I/O error: " ~ error.msg);
                mem.lastStatus = 1;
                return;
            }
            if (commandName == "fork" || commandName == "forkwait" || commandName == "wait" ||
                    commandName == "jobs" || commandName == "fg" || commandName == "bg") {
                try {
                    auto arguments = evalArguments();
                    if (commandName == "fork" || commandName == "forkwait") {
                        auto words = argv[1 .. $];
                        if (words.length && words[0] == "--") words = words[1 .. $];
                        if (words.length) throw new UsageError(commandName ~ ": unexpected word argument");
                        if (!arguments.hasBlock) throw new UsageError(commandName ~ " requires a Command block");
                        if (arguments.block.kind != ValueKind.commandValue || arguments.positional.length ||
                                (arguments.named !is null && arguments.named.length))
                            throw new YshTypeError(commandName ~ " expects only a Command block");
                        auto command = cast(YshCommand)arguments.block.callableValue;
                        // RequiredBlockAsFrag discards captured frames, as trap
                        // does. The OS child inherits the current frame.
                        mem.lastStatus = runSourceJob([command.source], mem,
                            (string stage, Memory child) { return command.evalInCurrentFrame(child); }, commandName == "fork");
                    } else {
                        if (arguments.hasBlock || typedArguments !is null)
                            throw new UsageError(commandName ~ " does not accept typed arguments");
                        if (commandName == "wait") {
                            auto traceScope = TraceScope(mem, "wait", argv);
                            mem.lastStatus = mem.jobs.waitBuiltin(argv[1 .. $], mem);
                        }
                        else if (commandName == "jobs") mem.lastStatus = mem.jobs.jobsBuiltin(argv[1 .. $], mem);
                        else if (commandName == "fg") mem.lastStatus = mem.jobs.foreground(argv[1 .. $], mem);
                        else mem.lastStatus = mem.jobs.background(argv[1 .. $], mem);
                    }
                } catch (UsageError error) { mem.errorFile.writeln("ysh-d: ", error.msg); mem.lastStatus = 2; }
                return;
            }
            if (commandName == "trap") {
                try {
                    auto arguments = evalArguments();
                    if (arguments.positional.length || (arguments.named !is null && arguments.named.length))
                        throw new YshTypeError("trap expects only a block argument");
                    if (arguments.hasBlock && arguments.block.kind != ValueKind.commandValue)
                        throw new YshTypeError("trap block should be Command");
                    auto block = arguments.hasBlock ? cast(YshCommand)arguments.block.callableValue : null;
                    auto fragment = block is null ? "" : block.source;
                    mem.lastStatus = mem.traps.builtin(argv[1 .. $], arguments.hasBlock, fragment, mem,
                        block !is null && block.multiline);
                } catch (UsageError error) {
                    mem.errorFile.writeln("ysh-d: ", error.msg);
                    mem.lastStatus = 2;
                }
                return;
            }
            if (commandName == "is-main" || commandName == "source-guard" || commandName == "use") {
                try {
                    if (typedArguments !is null || hasBlock)
                        throw new UsageError(commandName ~ " does not accept typed arguments");
                    auto words = argv[1 .. $];
                    if (commandName == "is-main") mem.lastStatus = mem.isMain ? 0 : 1;
                    else if (commandName == "use") {
                        import yshd.module_ysh : useModule;
                        mem.lastStatus = useModule(words, mem);
                    } else {
                        if (words.length && words[0] == "--") words = words[1 .. $];
                        if (!words.length || words[0].length && words[0][0] == '-')
                            throw new UsageError("source-guard requires a name");
                        auto seen = words[0] in mem.sourceGuards;
                        mem.lastStatus = seen !is null && !mem.options.get("redefine_source") ? 1 : 0;
                        if (seen !is null && mem.options.get("redefine_source"))
                            mem.errorFile.writeln("(interactive) Reloading source file '", words[0], "'");
                        mem.sourceGuards[words[0]] = true;
                    }
                } catch (UsageError error) {
                    mem.errorFile.writeln("ysh-d: ", error.msg);
                    mem.lastStatus = 2;
                }
                return;
            }
            if (commandName == "shvar") {
                try {
                    auto arguments = evalArguments();
                    if (!arguments.hasBlock) throw new UsageError("shvar requires a Command block");
                    if (arguments.block.kind != ValueKind.commandValue)
                        throw new YshTypeError("shvar block should be Command");
                    if (arguments.positional.length || (arguments.named !is null && arguments.named.length))
                        throw new YshTypeError("shvar expects only a block argument");
                    size_t start = 1;
                    if (argv.length > start && argv[start] == "--") ++start;
                    else if (argv.length > start && argv[start].length > 1 && argv[start][0] == '-')
                        throw new UsageError("shvar: invalid flag " ~ argv[start]);
                    if (argv.length == start) throw new UsageError("shvar: expected name=value");
                    EvalOptions options;
                    options.variables = new YshDict();
                    foreach (word; argv[start .. $]) {
                        auto equal = word.indexOf('=');
                        if (equal < 0) throw new UsageError("shvar: expected name=value");
                        options.variables.set(word[0 .. equal], Value.str(word[equal + 1 .. $]));
                        if (word[0 .. equal] == "PATH") mem.searchPath.clearCache();
                    }
                    withEvalBindings(mem, options, () {
                        (cast(YshCommand)arguments.block.callableValue).evalInCurrentFrame(mem);
                        return Value.nullValue();
                    });
                    mem.lastStatus = 0;
                } catch (UsageError error) {
                    mem.errorFile.writeln("ysh-d: ", error.msg);
                    mem.lastStatus = 2;
                }
                return;
            }
            if (commandName == "pushd" || commandName == "popd" || commandName == "dirs" || commandName == "pwd") {
                try {
                    if (typedArguments !is null || hasBlock)
                        throw new UsageError(commandName ~ " does not accept typed arguments");
                    mem.lastStatus = runDirectoryBuiltin(commandName, argv[1 .. $], mem);
                } catch (UsageError error) {
                    mem.errorFile.writeln("ysh-d: ", error.msg);
                    mem.lastStatus = 2;
                }
                return;
            }
            if (commandName == "redir" || commandName == "fopen") {
                auto arguments = evalArguments();
                if (!arguments.hasBlock) throw new UsageError(commandName ~ " requires a Command block");
                if (arguments.block.kind != ValueKind.commandValue)
                    throw new YshTypeError(commandName ~ " block should be Command");
                if (arguments.positional.length || (arguments.named !is null && arguments.named.length))
                    throw new YshTypeError(commandName ~ " expects only a block argument");
                // RunBlock evaluates the fragment in the current frame;
                // redirection setup and cleanup belong to its command owner.
                (cast(YshCommand)arguments.block.callableValue).evalInCurrentFrame(mem);
                mem.lastStatus = 0;
                return;
            }
            if (commandName == "push-registers") {
                if (argv.length > 1 && argv[1].length > 1 && argv[1][0] == '-' && argv[1] != "--") {
                    mem.errorFile.writeln("push-registers: invalid flag ", argv[1]);
                    mem.lastStatus = 2;
                    return;
                }
                auto arguments = evalArguments();
                if (!arguments.hasBlock) {
                    mem.errorFile.writeln("push-registers: expected a block arg");
                    mem.lastStatus = 2;
                    return;
                }
                if (arguments.block.kind != ValueKind.commandValue)
                    throw new YshTypeError("push-registers block should be Command");
                if (arguments.positional.length || (arguments.named !is null && arguments.named.length))
                    throw new YshTypeError("push-registers expects only a block argument");

                mem.pushRegisters(true);
                scope (exit) mem.popRegisters();
                (cast(YshCommand)arguments.block.callableValue).evalInCurrentFrame(mem);
                return;
            }
            if (commandName == "assert") {
                auto arguments = evalArguments();
                if (argv.length > 1 && argv[1].length > 1 && argv[1][0] == '-' && argv[1] != "--") {
                    mem.errorFile.writeln("assert: invalid flag ", argv[1]);
                    mem.lastStatus = 2;
                    return;
                }
                if (arguments.positional.length != 1 || arguments.hasBlock ||
                        (arguments.named !is null && arguments.named.length))
                    throw new YshTypeError("assert expects one typed argument");
                import yshd.expr : assertValue;
                assertValue(arguments.positional[0], mem);
                mem.lastStatus = 0;
                return;
            }
            if (commandName == "ctx") {
                auto arguments = evalArguments();
                if (argv.length < 2) throw new UsageError("ctx expects push, set, or emit");
                auto named = arguments.named is null ? new YshDict() : arguments.named;
                switch (argv[1]) {
                case "push":
                    if (arguments.positional.length != 1 || arguments.positional[0].kind != ValueKind.dict || named.length)
                        throw new YshTypeError("ctx push expects one Dict");
                    if (!arguments.hasBlock || arguments.block.kind != ValueKind.commandValue)
                        throw new YshTypeError("ctx push requires a Command block");
                    mem.contextStack ~= arguments.positional[0].dictValue;
                    scope (exit) --mem.contextStack.length;
                    // This dynamic-context builtin evaluates a command fragment
                    // in the current frame, as pure_ysh.Ctx does.
                    (cast(YshCommand)arguments.block.callableValue).evalInCurrentFrame(mem);
                    return;
                case "set":
                    if (arguments.positional.length || arguments.hasBlock)
                        throw new YshTypeError("ctx set expects only named arguments");
                    if (!mem.contextStack.length) throw new YshError("Could not find a context. Did you forget to ctx push?");
                    foreach (key, value; named) mem.contextStack[$ - 1].set(key, value);
                    break;
                case "emit":
                    if (argv.length < 3) throw new UsageError("ctx emit requires a target field");
                    if (arguments.positional.length != 1 || named.length || arguments.hasBlock)
                        throw new YshTypeError("ctx emit expects one value");
                    if (!mem.contextStack.length) throw new YshError("Could not find a context. Did you forget to ctx push?");
                    auto context = mem.contextStack[$ - 1];
                    auto field = context.find(argv[2]);
                    if (field is null) {
                        context.set(argv[2], Value.list([]));
                        field = context.find(argv[2]);
                    }
                    if (field.kind != ValueKind.list) throw new YshTypeError("ctx emit requires a List field");
                    field.listValue.items ~= arguments.positional[0];
                    break;
                default: throw new UsageError("Unknown ctx verb " ~ argv[1]);
                }
                mem.lastStatus = 0;
                return;
            }
            if (commandName == "append") {
                auto arguments = evalArguments();
                if (arguments.positional.length != 1 ||
                        (arguments.positional[0].kind != ValueKind.list && arguments.positional[0].kind != ValueKind.bashArrayValue) ||
                        (arguments.named !is null && arguments.named.length) || arguments.hasBlock)
                    throw new YshTypeError("append expects one List");
                auto start = argv.length > 1 && argv[1] == "--" ? 2 : 1;
                auto target = arguments.positional[0];
                if (target.kind == ValueKind.list) foreach (word; argv[start .. $]) target.listValue.items ~= Value.str(word);
                else {
                    long nextIndex;
                    foreach (key, unused; target.shellContainer) {
                        auto index = to!long(key);
                        if (index >= nextIndex) nextIndex = index + 1;
                    }
                    foreach (word; argv[start .. $]) target.shellContainer.set(to!string(nextIndex++), Value.str(word));
                }
                mem.lastStatus = 0;
                return;
            }
            if (commandName == "test" || commandName == "[") {
                if (typedArguments !is null || hasBlock) throw new YshTypeError("test does not accept typed arguments");
                import yshd.bracket : runTest;
                mem.lastStatus = runTest(argv, mem);
                return;
            }

            if (builtinOnly || (selectedBuiltin != BuiltinKind.none && selectedBuiltin != BuiltinKind.privateBuiltin))
                throw new YshError("Untranslated builtin: " ~ commandName);
            if (typedArguments !is null || hasBlock)
                throw new FatalRuntimeError("External commands don't accept typed args (OILS-ERR-200)");
            mem.canReplaceProcess = allowProcessReplacement_ && atProgramEnd();
            scope (exit) mem.canReplaceProcess = false;
            mem.lastStatus = runExternal(argv, mem, useDefaultPath);
            return;
        }

        pipeline ~= argv;
        mem.lastStatus = runPipeline(pipeline, mem);
        };
    }

    // builtin/completion_osh.py:CompGen and core/completion.py:UserSpec.
    private int runCompgen(string[] args, Memory mem) {
        import yshd.completion : completionActionCandidates, completionCommandWords, completionFilterMatches,
            findCompletionFunction, namedCompletionAction;
        string wordSource, prefix, suffix, filter, commandAction;
        YshProc callback;
        CompletionAction[] actions;
        auto options = new CompletionOptions;
        bool hasWordSource, hasFilter, hasCommand;
        size_t index;
        for (; index < args.length; ++index) {
            auto arg = args[index];
            if (arg == "--" || arg == "-") { ++index; break; }
            if (arg == "+") continue;
            if (!arg.length || (arg[0] != '-' && arg[0] != '+')) break;
            if (arg.startsWith("--")) throw new UsageError("compgen: invalid flag " ~ arg);
            foreach (flag; arg[1 .. $]) {
                switch (flag) {
                case 'W', 'P', 'S', 'F', 'X', 'C':
                    if (++index >= args.length)
                        throw new UsageError("compgen: expected argument to -" ~ flag);
                    if (flag == 'W') { wordSource = args[index]; hasWordSource = true; }
                    else if (flag == 'P') prefix = args[index];
                    else if (flag == 'S') suffix = args[index];
                    else if (flag == 'F') callback = findCompletionFunction(args[index], mem, "compgen");
                    else if (flag == 'C') { commandAction = args[index]; hasCommand = true; }
                    else { filter = args[index]; hasFilter = true; }
                    break;
                case 'o':
                    if (++index >= args.length) throw new UsageError("compgen: expected argument to -o");
                    options.set(args[index], arg[0] == '-', "compgen");
                    break;
                case 'A':
                    if (++index >= args.length) throw new UsageError("compgen: expected argument to -A");
                    actions ~= namedCompletionAction(args[index], "compgen");
                    break;
                case 'a': actions ~= CompletionAction.aliases; break;
                case 'b': actions ~= CompletionAction.binding; break;
                case 'c': actions ~= CompletionAction.command; break;
                case 'd': actions ~= CompletionAction.directory; break;
                case 'e': actions ~= CompletionAction.exported; break;
                case 'f': actions ~= CompletionAction.file; break;
                case 'j': actions ~= CompletionAction.jobs; break;
                case 'k': actions ~= CompletionAction.keyword; break;
                case 'u': actions ~= CompletionAction.user; break;
                case 'v': actions ~= CompletionAction.variable; break;
                default: throw new UsageError("compgen: invalid flag -" ~ flag);
                }
            }
        }
        if (!actions.length && callback is null && !hasCommand && !hasWordSource &&
                !options.defaultFiles && !options.fallbackDirectories)
            throw new UsageError("compgen: no actions defined in completion");
        auto toComplete = index < args.length ? args[index] : "";

        // Parse the entire argument before evaluating any substitutions.
        try {
            if (hasWordSource) {
                auto syntax = new ProgramParser("", true, returnMode_, false, mem.options);
                syntax.evaluateDoubleQuoted(wordSource, null, QuoteContext.plugin);
            }
        } catch (YshError error) {
            throw new UsageError("compgen: " ~ error.msg);
        }

        bool matched;
        void emit(string candidate, bool decorate, bool fromCallback = false) {
            if (!fromCallback && !candidate.startsWith(toComplete)) return;
            if (decorate) {
                if (hasFilter && !completionFilterMatches(filter, candidate)) return;
                mem.outputFile.writeln(prefix, candidate, suffix);
            } else mem.outputFile.writeln(candidate);
            matched = true;
        }
        void emitAction(CompletionAction action, bool decorate) {
            foreach (candidate; completionActionCandidates(action, toComplete, mem, prefix))
                emit(candidate.name, decorate);
        }
        if (callback !is null) {
            bool retry;
            foreach (candidate; runCompletionFunction(callback, "compgen", toComplete, null,
                    CompletionRequest.init, mem, retry))
                emit(candidate, true, true);
        }
        if (hasCommand)
            foreach (candidate; completionCommandWords(commandAction, "compgen", toComplete, "",
                    CompletionRequest.init, mem))
                emit(candidate, true, true);
        foreach (action; actions) emitAction(action, true);
        // The -W action runs after named/short actions, even if it was specified first.
        if (hasWordSource) {
            try {
                foreach (candidate; compgenWords(wordSource, mem)) emit(candidate, true);
            }
            catch (FatalRuntimeError error) {
                mem.writeDiagnostic("ysh-d: compgen: " ~ error.msg);
                return 1;
            } catch (Errexit error) {
                mem.writeDiagnostic("ysh-d: compgen: " ~ error.diagnostic);
                return 1;
            }
        }
        // Extra and fallback path actions are emitted without -P/-S.
        const useFallback = !matched;
        if (options.extraDirectories) emitAction(CompletionAction.directory, false);
        if (useFallback && options.defaultFiles) emitAction(CompletionAction.file, false);
        if (useFallback && options.fallbackDirectories) emitAction(CompletionAction.directory, false);
        return matched ? 0 : 1;
    }

    private string[] compgenWords(string wordSource, Memory mem) {
        auto evaluator = new ProgramParser("", false, returnMode_, false, mem.options);
        auto expanded = evaluator.evaluateDoubleQuoted(wordSource, mem, QuoteContext.plugin);
        string ifs = " \t\n";
        if (auto cell = mem.findDynamicCell("IFS")) {
            if (cell.value.kind != ValueKind.stringValue) {
                import yshd.value : InterpreterFailure;
                throw new InterpreterFailure("IFS should be Str");
            }
            ifs = cell.value.stringValue;
        }
        import yshd.split : splitWords;
        return splitWords(expanded, ifs);
    }

    private string completionWord(string raw, Memory mem) {
        if (!raw.length) return "";
        auto previous = mem.completingWord;
        mem.completingWord = true;
        scope (exit) mem.completingWord = previous;
        auto parser = new ProgramParser(raw, false, returnMode_, true, mem.options);
        return parser.readScalarWord(mem).text();
    }

    private int registerCompletion(string[] args, Memory mem) {
        import yshd.completion : parseCompletionSpec, printCompletionSpecs, listCompletionSpecs;
        if (!args.length) {
            printCompletionSpecs(mem);
            return 0;
        }
        if (args[0] == "-p") return listCompletionSpecs(mem, args[1 .. $]);
        string[] commands;
        auto spec = parseCompletionSpec(args, mem, commands);
        if (spec.hasWords) {
            try {
                auto syntax = new ProgramParser("", true, returnMode_, false, mem.options);
                syntax.evaluateDoubleQuoted(spec.wordSource, null, QuoteContext.plugin);
            } catch (YshError error) { throw new UsageError("complete: " ~ error.msg); }
        }
        foreach (command; commands) mem.completionSpecs[command] = spec;
        return 0;
    }

    private static int setCompletionOptions(string[] args, Memory mem) {
        auto changes = new CompletionOptions;
        for (size_t i; i < args.length && args[i].length;) {
            auto flag = args[i++];
            if (flag == "--" || flag == "-" || !flag.startsWith("-") && !flag.startsWith("+")) break;
            if (flag == "+") continue;
            foreach (ch; flag[1 .. $]) {
                if (ch != 'o' || i == args.length)
                    throw new UsageError("compopt: expected -o or +o followed by an option");
                changes.set(args[i++], flag[0] == '-', "compopt");
            }
        }
        if (mem.completionOptions is null) {
            mem.errorFile.writeln("compopt: not currently executing a completion function");
            return 1;
        }
        changes.applyTo(mem.completionOptions);
        return 0;
    }

    private static Value completionArray(string[] values) {
        auto array = new YshDict;
        foreach (i, value; values) array.set(to!string(i), Value.str(value));
        return Value.shellArray(array);
    }

    private static int adjustCompletion(string[] args, Memory mem) {
        import yshd.completion : completionLegacyWords;
        bool splitOptions;
        string omit;
        size_t i;
        while (i < args.length) {
            auto flag = args[i];
            if (flag == "-" || flag == "--") { ++i; break; }
            if (!flag.startsWith("-")) break;
            ++i;
            foreach (char ch; flag[1 .. $]) {
                switch (ch) {
                case 'n':
                    if (i == args.length) throw new UsageError("compadjust: expected an argument to -n");
                    omit = args[i++];
                    break;
                case 's': splitOptions = true; break;
                default: throw new UsageError("compadjust: invalid flag -" ~ ch);
                }
            }
        }
        const outputs = args[i .. $];
        foreach (name; outputs) {
            if (name != "cur" && name != "prev" && name != "words" && name != "cword")
                throw new UsageError("compadjust: invalid output variable " ~ name);
        }
        auto input = mem.getShellCell("COMP_ARGV");
        if (input is null || input.value.kind != ValueKind.bashArrayValue)
            throw new UsageError("COMP_ARGV should be an array");
        string breaks;
        if (omit.indexOf(':') < 0) breaks ~= ':';
        if (!splitOptions && omit.indexOf('=') < 0) breaks ~= '=';
        auto adjusted = completionLegacyWords(shellArrayValues(input.value), breaks);
        auto current = adjusted.length ? adjusted[$ - 1] : "";
        auto previous = adjusted.length >= 2 ? adjusted[$ - 2] : "";
        if (splitOptions) {
            const equals = current.startsWith("--") ? current.indexOf('=') : -1;
            if (equals >= 0) {
                previous = current[0 .. equals];
                current = current[equals + 1 .. $];
            }
            mem.setShellVar("split", Value.str(equals >= 0 ? "true" : "false"));
        }
        import std.algorithm : canFind;
        if (outputs.canFind("words")) mem.setShellVar("words", completionArray(adjusted));
        if (outputs.canFind("cur")) mem.setShellVar("cur", Value.str(current));
        if (outputs.canFind("prev")) mem.setShellVar("prev", Value.str(previous));
        if (outputs.canFind("cword"))
            mem.setShellVar("cword", Value.str(to!string(cast(ptrdiff_t)adjusted.length - 1)));
        return 0;
    }

    private static string completionBaseName(string command) {
        import std.string : lastIndexOf;
        return command[cast(size_t)(command.lastIndexOf('/') + 1) .. $];
    }

    private static CompletionSpec namedCompletionSpec(string command, Memory mem) {
        auto spec = mem.completionSpecs.get(command, null);
        return spec is null ? mem.completionSpecs.get(completionBaseName(command), null) : spec;
    }

    private string[] runCompletionFunction(YshProc proc, string command, string prefix, string[] argv,
            CompletionRequest request, Memory mem, out bool retry) {
        import yshd.completion : completionLegacyWords;
        auto legacyWords = completionLegacyWords(argv);
        mem.setGlobal("COMPREPLY", completionArray(null));
        mem.setGlobal("COMP_ARGV", completionArray(argv));
        mem.setGlobal("COMP_WORDS", completionArray(legacyWords));
        mem.setGlobal("COMP_LINE", Value.str(request.line));
        mem.setGlobal("COMP_CWORD", Value.str(to!string(cast(ptrdiff_t)legacyWords.length - 1)));
        mem.setGlobal("COMP_POINT", Value.str(to!string(request.end)));

        auto name = completionBaseName(command);
        auto before = mem.completionSpecs.get(name, null);
        try {
            auto result = proc.invoke([command, prefix, argv.length > 1 ? argv[$ - 2] : ""], mem);
            if (result.integerValue == 124) {
                retry = mem.completionSpecs.get(name, null) !is before;
                return [];
            }
        } catch (Errexit error) {
            error.report(mem);
        } catch (ShellExit error) {
            mem.errorFile.writeln("Attempted to exit from completion hook.");
        } catch (YshError error) {
            mem.errorFile.writeln("ysh-d: ", error.msg);
        }

        auto reply = mem.findGlobalCell("COMPREPLY");
        if (reply is null) {
            mem.errorFile.writeln("osh error: completion function unset COMPREPLY");
            return [];
        }
        auto value = reply.value;
        if (value.kind == ValueKind.stringValue) return [value.stringValue];
        if (value.kind == ValueKind.bashArrayValue) return shellArrayValues(value);
        mem.errorFile.writeln("osh error: COMPREPLY should be an array or a string, got ", kindName(value));
        return [];
    }

    private auto registeredCompletion(CompletionSpec spec, string command, string[] argv, CompletionRequest request,
            Memory mem, out CompletionOptions options, out bool retry) {
        import yshd.completion : CompletionAction, CompletionCandidate, completionActionCandidates,
            completionCommandWords, completionFilterMatches;
        options = new CompletionOptions;
        options.filenames = spec.options.filenames;
        options.nospace = spec.options.nospace;
        auto prefix = argv[$ - 1];
        CompletionCandidate[] matches;
        void append(CompletionCandidate candidate) {
            if (spec.hasFilter && !completionFilterMatches(spec.filter, candidate.name)) return;
            candidate.name = spec.prefix ~ candidate.name ~ spec.suffix;
            matches ~= candidate;
        }
        if (spec.callback !is null) {
            auto previous = mem.completionOptions;
            mem.completionOptions = options;
            scope (exit) mem.completionOptions = previous;
            auto words = runCompletionFunction(spec.callback, command, prefix, argv, request, mem, retry);
            if (retry) return matches;
            foreach (word; words)
                append(CompletionCandidate(word, false, true));
        }
        if (spec.hasCommand)
            foreach (word; completionCommandWords(spec.commandAction, command, prefix,
                    argv.length > 1 ? argv[$ - 2] : "", request, mem))
                append(CompletionCandidate(word, false, true));
        foreach (action; spec.actions)
            foreach (candidate; completionActionCandidates(action, prefix, mem, spec.prefix)) append(candidate);
        if (spec.hasWords) foreach (word; compgenWords(spec.wordSource, mem))
            if (word.startsWith(prefix)) append(CompletionCandidate(word));
        const useFallback = !matches.length;
        if (spec.options.extraDirectories)
            matches ~= completionActionCandidates(CompletionAction.directory, prefix, mem);
        if (useFallback && spec.options.defaultFiles)
            matches ~= completionActionCandidates(CompletionAction.file, prefix, mem);
        if (useFallback && spec.options.fallbackDirectories)
            matches ~= completionActionCandidates(CompletionAction.directory, prefix, mem);
        return matches;
    }

    private static HistoryWordTrail completionTrail(string source, Memory mem, size_t start = 0) {
        auto trail = new HistoryWordTrail;
        trail.completing = true;
        try {
            auto parser = new ProgramParser(source[start .. $], true, ReturnMode.shell, false, mem.options);
            parser.historyTrail_ = trail;
            parser.historySourceOffset_ = start;
            if (parser.current_.kind != TokenKind.eof && parser.current_.kind != TokenKind.newline)
                parser.parseLogicalLine();
        } catch (YshError error) {
            // Incomplete syntax is ordinary here. Retain its successfully
            // parsed completion position.
        }
        return trail;
    }

    // The word parser normally consumes a whole expansion or quoted token.
    // At a cursor inside it there is no complete word to put on the trail.
    // Inspect the opener in its original lexical context, without evaluating
    // a word or running a completion action. Inside a double quote, allow
    // a pending arithmetic expansion, parameter default and the quote to
    // close around the probe. Outside quotes we stop at its dollar token.
    private static bool completionOpener(string line, size_t marker, Memory mem) {
        size_t before = marker;
        while (before && line[before - 1] == '\\') --before;
        if ((marker - before) % 2) return false;
        auto probe = line[0 .. marker] ~ "$x))}\"";
        auto lexer = new Lexer(probe, true, 0, true, mem.options);
        try {
            while (lexer.offset <= marker) {
                auto token = lexer.next();
                if (token.kind == TokenKind.eof) return false;
                if (token.offset == marker) return token.kind == TokenKind.dollar;
                if (token.kind == TokenKind.doubleQuoted && lexer.offset == probe.length) return true;
            }
        } catch (YshError) {}
        return false;
    }

    // core/completion.py:RootCompleter.Matches gives variable tokens priority
    // over redirect paths and registered callbacks. Keep the entire spelling
    // through the cursor and append only the untyped suffix.
    private static size_t completionVariableStart(string line, Memory mem) {
        if (line.indexOf('$') < 0 && line.indexOf("((") < 0) return size_t.max;
        size_t start = line.length;
        while (start && asciiIdentifierContinue(line[start - 1])) --start;
        if (start < line.length && !asciiIdentifierStart(line[start])) return size_t.max;
        auto left = line[0 .. start];
        foreach (opening; ["$", "${", "${#", "${!"]) {
            if (!left.endsWith(opening)) continue;
            if (!opening.endsWith("{") && opening.length > 1 && start == line.length) break;
            auto marker = start - opening.length;
            if (marker && line[marker - 1] == '$' && completionOpener(line, marker - 1, mem))
                return size_t.max; // $$ is a special parameter.
            return completionOpener(line, marker, mem) ? start : size_t.max;
        }
        if (start == line.length || mem.options.get("no_parse_sh_arith")) return size_t.max;
        const open = left.lastIndexOf("((");
        if (open < 0) return size_t.max;
        const substitution = open && line[open - 1] == '$';
        if (!substitution && open && " \t\n;|&".indexOf(line[open - 1]) < 0) return size_t.max;
        if (!completionOpener(line, substitution ? open - 1 : open, mem)) return size_t.max;
        try { shellArithmeticEnd(line, open); }
        catch (YshError) { return start; }
        return size_t.max;
    }

    private static size_t completionCommandStart(string line, Memory mem) {
        const dollar = line.lastIndexOf("$(");
        const backtick = line.lastIndexOf('`');
        if (backtick > dollar && !mem.options.get("no_parse_backticks") &&
                completionOpener(line, backtick, mem)) return backtick + 1;
        if (dollar < 0 || line[dollar .. $].startsWith("$((") ||
                !completionOpener(line, dollar, mem)) return 0;
        try { commandFragmentClose(line, dollar + 2, mem.options, null); }
        catch (YshError) { return dollar + 2; }
        return 0;
    }

    private string completionAliasTarget(string source, HistoryWordTrail trail, Memory mem) {
        if (!mem.options.get("expand_aliases")) return null;
        import std.algorithm : canFind;
        import std.string : representation;
        bool[string] expanded;
        while (trail.words.length) {
            auto word = trail.words[0];
            if (word.end == source.length) break;
            auto raw = source[word.start .. word.end];
            auto definition = raw in mem.aliases;
            if (definition is null || raw in expanded) break;
            if (raw.representation.canFind!(ch => "'\"\\$`".indexOf(cast(char)ch) >= 0)) break;
            expanded[raw] = true;
            // Reparse the alias with the untouched arguments and completion
            // byte. No commands or substitutions in the alias are run.
            source = *definition ~ " " ~ source[word.end .. $];
            trail = completionTrail(source, mem);
        }
        if (!expanded.length || !trail.words.length) return null;
        auto word = trail.words[0];
        auto end = word.end == source.length ? word.end - 1 : word.end;
        return completionWord(source[word.start .. end], mem);
    }

    private string[] completionMatches(CompletionRequest request, Memory mem, size_t pendingLength = 0) {
        import std.algorithm : all;
        import std.string : lastIndexOf, representation;
        import yshd.completion : CompletionCandidate, CompletionAction, completionCommands,
            completionActionCandidates, completionUserNames, quoteCompletion;
        import yshd.completion_files : completionIsDirectory, completionPaths;
        import yshd.tilde : tildeUserByte;
        // The dummy byte makes the word at the cursor visible to the same
        // nonexecuting command parser that tracks history word positions.
        const line = request.line[0 .. request.end];
        string[] matches;
        const variable = completionVariableStart(line, mem);
        if (variable != size_t.max) {
            auto prefix = line[variable .. $];
            foreach (name; mem.completionVariableNames(prefix))
                matches ~= line ~ name[prefix.length .. $];
            return matches;
        }
        auto source = line ~ "x";
        auto trail = completionTrail(source, mem);
        if (trail.redirectPath.end != source.length &&
                (!trail.words.length || trail.words[$ - 1].end != source.length)) {
            const start = completionCommandStart(line, mem);
            if (start) trail = completionTrail(source, mem, start);
        }
        // Some incomplete contexts, including command substitutions and
        // block arguments, have no word at the cursor yet. Retain the
        // existing physical-line behavior only in this case. Choose the
        // context before running any registered completion action.
        if (pendingLength && trail.redirectPath.end != source.length &&
                (!trail.words.length || trail.words[$ - 1].end != source.length)) {
            auto local = CompletionRequest(request.line[pendingLength .. $], request.end - pendingLength);
            auto localMatches = completionMatches(local, mem);
            foreach (ref match; localMatches) match = request.line[0 .. pendingLength] ~ match;
            return localMatches;
        }

        try {
            if (trail.redirectPath.end == source.length) {
                auto prefix = completionWord(line[trail.redirectPath.start .. $], mem);
                foreach (candidate; completionPaths(prefix, false)) {
                    auto suffix = candidate[prefix.length .. $];
                    if (completionIsDirectory(candidate)) suffix ~= '/';
                    matches ~= line ~ quoteCompletion(suffix);
                }
            } else if (trail.words.length && trail.words[$ - 1].end == source.length) {
                const start = trail.words[$ - 1].start;
                auto raw = line[start .. $];
                // Compound commands can put the word in a mode selected by
                // the parser, e.g. immediately after a YSH case pattern.
                if (raw.startsWith("$") && raw[1 .. $].representation.all!(ch => asciiIdentifierContinue(cast(char)ch))) {
                    auto prefix = raw[1 .. $];
                    foreach (name; mem.completionVariableNames(prefix))
                        matches ~= line ~ name[prefix.length .. $];
                } else if (raw.startsWith("~") && raw[1 .. $].representation.all!(ch => tildeUserByte(cast(char)ch))) {
                    auto prefix = raw[1 .. $];
                    foreach (name; completionUserNames(prefix, mem))
                        matches ~= line ~ quoteCompletion(name[prefix.length .. $]) ~ "/";
                } else {
                    // compexport describes a physical line for command and
                    // path matches. Its indentation belongs to that line.
                    const first = pendingLength ? 0 : cast(size_t)(line[0 .. start].lastIndexOf('\n') + 1);
                    auto head = line[first .. start];
                    string[] argv;
                    foreach (word; trail.words)
                        argv ~= completionWord(line[word.start .. word.end < line.length ? word.end : line.length], mem);
                    auto command = argv[0];
                    if (argv.length > 1 && namedCompletionSpec(command, mem) is null) {
                        auto target = completionAliasTarget(source, trail, mem);
                        if (target !is null && namedCompletionSpec(target, mem) !is null)
                            command = target;
                    }
                    CompletionOptions options;
                    CompletionCandidate[] candidates;
                    bool retry;
                    do {
                        auto spec = argv.length == 1 ? mem.completionSpecs.get("__first", null) :
                            namedCompletionSpec(command, mem);
                        if (spec is null && argv.length > 1) spec = mem.completionSpecs.get("__fallback", null);
                        if (spec !is null)
                            candidates = registeredCompletion(spec, command, argv, request, mem, options, retry);
                        else {
                            retry = false;
                            options = new CompletionOptions;
                            candidates = argv.length == 1 ? completionCommands(argv[0], mem) :
                                completionActionCandidates(CompletionAction.file, argv[$ - 1], mem);
                        }
                    } while (retry);
                    foreach (candidate; candidates) {
                        if ((candidate.path || options.filenames) && completionIsDirectory(candidate.name))
                            matches ~= head ~ quoteCompletion(candidate.name) ~ "/";
                        else {
                            auto displayed = candidate.prequoted ? candidate.name : quoteCompletion(candidate.name);
                            matches ~= head ~ displayed ~ (options.nospace ? "" : " ");
                        }
                    }
                }
            }
        } catch (FatalRuntimeError error) {
            // The reference omits candidates whose word cannot be evaluated.
        }
        return matches;
    }

    private int runCompexport(string[] args, Memory mem) {
        import yshd.completion : parseCompletionRequest;
        import yshd.io_ysh : encodeJ8String;
        auto request = parseCompletionRequest(args);
        auto matches = completionMatches(request, mem);
        if (request.tsv8) mem.errorFile.writeln("TSV8 format not implemented");
        else foreach_reverse (match; matches) mem.outputFile.writeln(encodeJ8String(match));
        return 0;
    }

    private void flushBuiltinOutput(Memory mem, string builtinName, bool reportErrors) {
        auto output = mem.descriptorFile(1);
        if (!output.isOpen) return;
        try { output.flush(); }
        catch (ErrnoException error) {
            if (!reportErrors) return;
            mem.writeDiagnostic("ysh-d: " ~ builtinName ~ " builtin I/O error: " ~ error.msg);
            mem.lastStatus = 1;
        }
    }

    // Parsed builtins still enter the same runtime boundary as argv-dispatched
    // builtins. Their argument expressions are evaluated before this call.
    private void runParsedBuiltin(Memory mem, string builtinName, void delegate() body) {
        bool reportFlushError = true;
        scope (exit) flushBuiltinOutput(mem, builtinName, reportFlushError);
        scope (failure) reportFlushError = false;
        try { body(); }
        catch (UsageError error) {
            reportFlushError = false;
            mem.writeDiagnostic("ysh-d: " ~ error.msg);
            mem.lastStatus = 2;
        } catch (ClosedDescriptorError error) {
            reportFlushError = false;
            mem.writeDiagnostic("ysh-d: " ~ builtinName ~ " builtin I/O error: " ~ error.msg);
            mem.lastStatus = 1;
        } catch (ErrnoException error) {
            reportFlushError = false;
            mem.writeDiagnostic("ysh-d: " ~ builtinName ~ " builtin I/O error: " ~ error.msg);
            mem.lastStatus = 1;
        }
    }

    private void parseShopt(Memory mem) {
        advance(); // shopt
        string[] words;
        while (!isEndStatement(current_.kind) && current_.kind != TokenKind.leftBrace)
            words ~= readCommandWord(mem);
        bool hasBlock = current_.kind == TokenKind.leftBrace;
        auto body = hasBlock ? collectBlock() : "";
        if (syntaxOnly_) {
            if (hasBlock) parseBlockArgument(body, false);
            return;
        }
        runShopt(words, hasBlock, body, mem, multiline_, &spliceSyntax_);
    }

    private void runShopt(string[] words, bool hasBlock, string body, Memory mem,
            bool bodyMultiline = false, const SpliceSyntax* spliceSyntax = null) {
        try {
            bool setting, enabled, query, setOptions;
            size_t index;
            for (; index < words.length; ++index) {
                auto word = words[index];
                if (word == "--") { ++index; break; }
                if (word == "--set") { setting = true; enabled = true; continue; }
                if (word == "--unset") { setting = true; enabled = false; continue; }
                if (word.length < 2 || word[0] != '-') break;
                foreach (flag; word[1 .. $]) {
                    switch (flag) {
                    case 's': setting = true; enabled = true; break;
                    case 'u': setting = true; enabled = false; break;
                    case 'q': query = true; break;
                    case 'p': break;
                    case 'o': setOptions = true; break;
                    default: throw new UsageError("shopt: invalid flag " ~ word);
                    }
                }
            }
            auto names = words[index .. $];
            if (query) {
                if (hasBlock) throw new UsageError("shopt -q does not accept a block");
                mem.lastStatus = 0;
                foreach (name; names) {
                    auto number = ShellOptions.number(name, mem.options.get("ignore_shopt_not_impl"));
                    if (!mem.options.get(number)) { mem.lastStatus = 1; break; }
                }
                return;
            }
            if (setting) {
                if (hasBlock) {
                    size_t[] numbers;
                    foreach (name; names) numbers ~= mem.options.expand(name);
                    mem.options.push(numbers, enabled);
                    scope (exit) mem.options.pop(numbers);
                    .executeProgram(body, mem, false, bodyMultiline, null, false, spliceSyntax);
                } else {
                    foreach (name; names) mem.setShopt(name, enabled);
                }
                mem.lastStatus = 0;
                return;
            }
            if (hasBlock) throw new UsageError("shopt requires --set or --unset with a block");
            if (setOptions && names.length) {
                // Validate each set option only as it is printed. Earlier
                // output remains visible if a later option is invalid.
                mem.lastStatus = 0;
                foreach (name; names) {
                    auto number = ShellOptions.number(name);
                    if (ShellOptions.spec(number).builtin != "set")
                        throw new UsageError("invalid option '" ~ name ~ "' (try shopt)");
                    bool value = mem.options.get(number);
                    mem.outputFile.writeln("set ", value ? "-o " : "+o ", name);
                    if (!value) mem.lastStatus = 1;
                }
                return;
            }
            size_t[] numbers;
            bool singleNames;
            if (names.length == 0) numbers = mem.options.visible(setOptions);
            else foreach (name; names) {
                numbers ~= mem.options.expand(name);
                if (!ShellOptions.isGroup(name)) singleNames = true;
            }
            bool anyFalse;
            foreach (number; numbers) {
                bool value = mem.options.get(number);
                anyFalse = anyFalse || !value;
                auto name = ShellOptions.spec(number).name;
                if (setOptions) mem.outputFile.writeln("set ", value ? "-o " : "+o ", name);
                else mem.outputFile.writeln("shopt -", value ? "s " : "u ", name);
            }
            mem.lastStatus = singleNames && anyFalse ? 1 : 0;
        } catch (UsageError error) {
            mem.errorFile.writeln("ysh-d: ", error.msg);
            mem.lastStatus = 2;
        }
    }

    private void parseExpressionDisplay(Memory mem) {
        advance(); // =
        auto expression = collectRhs();
        auto value = evaluateTestList(expression, mem);
        mem.outputFile.writeln(prettyValue(value, terminalWidth(mem.outputFile.fileno())));
        mem.lastStatus = 0;
    }

    private void parseNoOp(Memory mem) {
        advance(); // :
        while (!isEndStatement(current_.kind)) readCommandWord(mem);
        mem.lastStatus = 0;
    }

    private void parseSource(Memory mem) {
        advance(); // source
        string[] words;
        while (!isEndStatement(current_.kind)) words ~= readCommandWord(mem);
        runSource(words, mem);
    }

    private void runSource(string[] words, Memory mem) {
        bool embedded;
        if (words.length && words[0] == "--builtin") { embedded = true; words = words[1 .. $]; }
        else if (words.length && words[0] == "--") words = words[1 .. $];
        if (!words.length || words[0].length && words[0][0] == '-') {
            mem.errorFile.writeln("source requires a file path");
            mem.lastStatus = 2;
            return;
        }
        auto path = words[0];
        if (path.startsWith("///")) { embedded = true; path = path[3 .. $]; }
        string source;
        if (embedded) {
            import yshd.resources : standardLibrarySource;
            if (!standardLibrarySource(path, source)) {
                mem.errorFile.writeln("source: no builtin file '", path, "'");
                mem.lastStatus = 1;
                return;
            }
        } else {
            auto found = mem.searchPath.lookupOne(path, false);
            if (found !is null) path = found;
            try { source = cast(string)read(path); }
            catch (FileException error) {
                mem.errorFile.writeln("ysh-d: ", error.msg);
                mem.lastStatus = 1;
                return;
            }
        }
        auto traceScope = TraceScope(mem, "source", ["source"] ~ words);
        import yshd.debug_frame : DebugScope;
        auto debugSite = DebugScope(mem, mem.currentCommandLocation, "source", path, true);
        auto savedMode = mem.returnMode;
        auto savedMain = mem.isMain;
        mem.returnMode = ReturnMode.shell;
        mem.isMain = false;
        auto savedArguments = words.length > 1 ? mem.pushShellArguments(words[1 .. $]) : null;
        mem.pushSourceDirectory(embedded ? "stdlib/" ~ path : path);
        scope (exit) {
            mem.returnMode = savedMode;
            mem.isMain = savedMain;
            if (savedArguments !is null) mem.popShellArguments(savedArguments);
            --mem.sourceDirectories.length;
        }
        try {
            mem.registerSource(source, 1, embedded ? "stdlib/" ~ path : words[0], true);
            .executeProgram(source, mem);
        } catch (ProcReturn control) {
            mem.lastStatus = control.status;
        } catch (YshError error) {
            if (cast(ParseError)error is null && cast(LexError)error is null) throw error;
            reportSourceError(mem, error);
            mem.lastStatus = error.status;
        }
    }

    private void runEval(string[] words, Memory mem) {
        auto location = mem.firstCommandOperandLocation;
        if (!location.lineText.length) location = mem.currentCommandLocation;
        if (words.length && words[0] == "--") {
            words = words[1 .. $];
        } else if (words.length && words[0].length > 1 && words[0][0] == '-') {
            const flag = words[0][1] == '0' ? "-Z" : words[0][0 .. 2];
            mem.diagnostic(formatSourceDiagnostic(location, "'eval' doesn't accept flag " ~ flag));
            mem.lastStatus = 2;
            return;
        }
        if (mem.options.get("simple_eval_builtin") && words.length != 1) {
            const message = words.length ? "'eval' requires exactly 1 argument" : "'eval' requires code string";
            mem.diagnostic(formatSourceDiagnostic(mem.currentCommandLocation, message));
            mem.lastStatus = 2;
            return;
        }
        auto traceScope = TraceScope(mem, "eval");
        import yshd.debug_frame : DebugScope;
        auto debugSite = DebugScope(mem, location);
        auto code = words.length == 1 ? words[0] : words.join(" ");
        auto source = mem.evalSource(code, format("[ eval arg at line %s of %s ]", location.line, location.label));
        try {
            if (!evaluateProgramSource(source, mem, true)) mem.lastStatus = 0;
        } catch (Errexit control) {
            control.report(mem);
            mem.lastStatus = control.status;
        } catch (YshError error) {
            // The nested batch returns a fatal status to the eval command.
            // Nounset still exits a non-interactive shell, and shell control
            // flow does not travel through the YshError hierarchy.
            if (cast(UnsetVariableError)error !is null && !mem.options.get("interactive"))
                throw error;
            const syntaxError = cast(ParseError)error !is null || cast(LexError)error !is null;
            reportSourceError(mem, error, syntaxError || error.msg.startsWith("fatal: ") ? "" : "fatal: ");
            mem.lastStatus = error.status;
        }
    }

    private void runCd(string[] words, YshCommand block, Memory mem) {
        bool physical;
        size_t index;
        for (; index < words.length; ++index) {
            if (words[index] == "--") { ++index; break; }
            if (words[index] == "-P") { physical = true; continue; }
            if (words[index] == "-L") { physical = false; continue; }
            break;
        }
        auto operands = words[index .. $];
        if (mem.options.get("strict_arg_parse") && operands.length > 1) throw new UsageError("cd accepts at most one path");
        if (block !is null && !operands.length) throw new UsageError("cd requires a path when passed a block");
        auto target = operands.length ? operands[0] : mem.getEnv("HOME");
        if (!target.length && !operands.length) { mem.errorFile.writeln("cd: HOME is not set"); mem.lastStatus = 1; return; }
        if (target == "-") {
            auto old = mem.getCell("OLDPWD");
            if (old is null || old.value.kind != ValueKind.stringValue) {
                mem.errorFile.writeln("cd: OLDPWD is not set"); mem.lastStatus = 1; return;
            }
            target = old.value.stringValue;
            mem.outputFile.writeln(target);
        }
        import std.path : buildNormalizedPath, isAbsolute;
        import std.file : getcwd;
        auto previousDirectory = mem.workingDirectory;
        auto destination = isAbsolute(target) ? buildNormalizedPath(target) : buildNormalizedPath(previousDirectory, target);
        if (physical) destination = physicalDirectory(isAbsolute(target) ? target : previousDirectory ~ "/" ~ target);
        try {
            chdir(destination);
        } catch (Exception error) {
            mem.errorFile.writeln("cd: ", error.msg);
            mem.lastStatus = 1;
            return;
        }
        if (block !is null) {
            // A forwarded block belongs to its defining scope. As with a
            // literal cd block, declarations live there after cd returns.
            // Select its module before updating PWD and through restoration.
            auto previousGlobal = mem.setActiveGlobalFrame(block.moduleFrame);
            scope (exit) mem.setActiveGlobalFrame(previousGlobal);
            bool forwarded = mem.currentFrame !is block.captured;
            if (forwarded) mem.pushFrame(block.captured);
            scope (exit) if (forwarded) mem.popFrame();
            mem.directoryStack.push(destination);
            bool restoreFailed, restored;
            void restoreDirectory() {
                if (restored) return;
                restored = true;
                restoreFailed = !popDirectory(mem, "cd");
            }
            scope (exit) restoreDirectory();
            setDirectory(mem, destination);
            block.evalInCurrentFrame(mem);
            // Restore before deciding the builtin's status. Nonlocal control
            // still runs the same cleanup through the scope guard.
            restoreDirectory();
            mem.lastStatus = restoreFailed ? 1 : 0;
        } else {
            setDirectory(mem, destination);
            mem.setGlobal("OLDPWD", Value.str(previousDirectory));
            mem.globalFrame.cells.get("OLDPWD").exported = true;
            mem.baseEnvironment.set("OLDPWD", Value.str(previousDirectory));
            mem.directoryStack.replace(destination);
            mem.lastStatus = 0;
        }
    }

    private string collectParameterDefault() {
        auto start = current_.offset;
        auto end = start;
        int depth;
        while (current_.kind != TokenKind.eof) {
            if (depth == 0 && (current_.kind == TokenKind.comma ||
                    current_.kind == TokenKind.semicolon ||
                    current_.kind == TokenKind.rightParen)) {
                end = current_.offset;
                break;
            }
            end = current_.offset + current_.text.length;
            adjustDepth(depth, current_.kind);
            advance();
        }
        return strip(source_[start .. end]);
    }

    private void parseReturn(Memory mem) {
        auto keyword = current_;
        recordKeyword();
        advance(); // return
        if (returnMode_ == ReturnMode.functionValue) {
            if (current_.kind != TokenKind.leftParen)
                throw new ParseError("func return requires one typed argument in parentheses");
            auto start = current_.offset;
            if (sourceTokenTape_ !is null) {
                if (!spaceBeforeArguments()) throw new ParseError("Space required before (");
                if (source_[start .. $].startsWith("(("))
                    throw new ParseError("Shell-style returns not allowed here");
            }
            size_t close;
            collectParenthesizedExpression(false, &close);
            SyntaxNode syntaxValue;
            auto arguments = parseTypedArguments(source_[start .. close + 1], true,
                retainSyntaxTree_ ? &syntaxValue : null);
            auto expression = retainSyntaxTree_ ? null : arguments.singleExpression();
            if (!isEndStatement(current_.kind)) throw new ParseError("unexpected argument after typed return");
            if (syntaxValue !is null)
                syntaxCommands_ ~= SyntaxNode.record("command.Retval", [
                    SyntaxField("keyword", SyntaxNode.token("ControlFlow_Return", keyword.text)),
                    SyntaxField("val", syntaxValue),
                ]);
            if (syntaxOnly_) return;
            auto optionNumbers = mem.options.pushExpression();
            scope (exit) mem.options.pop(optionNumbers);
            throw new FunctionReturn(expression.eval(mem));
        }
        if (current_.kind == TokenKind.leftParen)
            throw new ParseError("typed return is only allowed inside func");
        parseShellControlArguments(keyword, mem);
    }

    // Locate the matching delimiter without checking declarations in an
    // incomplete scope. The enclosing parser checks the retained bodies in
    // source order, after it has installed the function parameters.
    private void scanCase() {
        const previousMode = syntaxOnly_;
        auto rewrite = sourceRewrite_;
        // This pass only locates a delimiter. Observe the actual arm
        // parse once, when the surrounding scope has been installed.
        auto tape = sourceTokenTape_;
        sourceTokenTape_ = null;
        syntaxOnly_ = true;
        sourceRewrite_ = null;
        scope (exit) {
            sourceTokenTape_ = tape;
            sourceRewrite_ = rewrite;
            syntaxOnly_ = previousMode;
        }
        parseCase(null, false);
    }

    private void parseCase(Memory mem, bool checkBodies = true, bool previewArm = false) {
        auto keyword = current_;
        advance(); // case
        const retain = checkBodies && retainSyntaxTree_;
        if (current_.kind != TokenKind.leftParen) {
            parseOldCase(mem, keyword, retain, checkBodies);
            return;
        }
        if (sourceTokenTape_ !is null) {
            if (source_[current_.offset .. $].startsWith("(("))
                throw new ParseError("Expected a word after case");
            sourceTokenTape_.token(source_[keyword.offset .. keyword.offset + keyword.text.length], "KW_Case");
        }
        // The reference leaves the complete expression case, including its
        // arm bodies, verbatim in the output.
        auto rewrite = sourceRewrite_;
        if (rewrite !is null && parserOptions_ !is null && !parserOptions_.get("parse_paren"))
            rewrite.unsupported(source_, keyword.offset, "an expression case in OSH mode");
        sourceRewrite_ = null;
        scope (exit) sourceRewrite_ = rewrite;
        string subjectSource;
        CaseArm[] arms;
        SyntaxNode subjectSyntax;
        SyntaxNode[] syntaxArms;
        try {
            subjectSource = collectParenthesizedExpression();
            if (retain) subjectSyntax = syntaxExpression(subjectSource);
            else validateTestList(subjectSource);
            const opening = current_.offset;
            if (sourceTokenTape_ !is null && current_.kind == TokenKind.leftBrace && !completeCommandWord(source_, current_))
                throw new ParseError("Expected a separate opening brace after case");
            require(TokenKind.leftBrace, "{");
            if (sourceTokenTape_ !is null) sourceTokenTape_.token(source_[opening .. opening + 1], "Lit_LBrace");
            nextCaseArm(opening + 1);
            while (current_.kind != TokenKind.rightBrace) {
                if (current_.kind == TokenKind.eof) throw new ParseError("Unterminated case statement");
                CaseArm arm;
                SyntaxNode left;
                SyntaxNode[] syntaxPatterns;
                const patternStart = current_.offset;
                if (current_.kind == TokenKind.leftParen) {
                    // The expression grammar consumes the entire alternative
                    // list, including each pipe. Retain it as one span.
                    auto tape = sourceTokenTape_;
                    sourceTokenTape_ = null;
                    scope (exit) sourceTokenTape_ = tape;
                    arm.kind = CasePatternKind.expressions;
                    if (retain) left = SyntaxNode.token("Op_LParen", "(");
                    while (true) {
                        lexer_.beginCasePattern();
                        auto pattern = collectParenthesizedExpression();
                        if (pattern == "else") {
                            if (arm.patterns.length) throw new ParseError("(else) must be the sole pattern");
                            arm.kind = CasePatternKind.otherwise;
                        } else {
                            if (retain) syntaxPatterns ~= syntaxExpression(pattern, SyntaxExpressionMode.casePattern);
                            else .validateExpression(pattern, parserOptions_, &spliceSyntax_, true);
                            arm.patterns ~= pattern;
                        }
                        skipCaseNewlines();
                        if (current_.kind != TokenKind.pipe) break;
                        if (arm.kind == CasePatternKind.otherwise) throw new ParseError("(else) cannot have alternatives");
                        advance();
                        skipCaseNewlines();
                        if (current_.kind != TokenKind.leftParen)
                            throw new ParseError("Expression case patterns must be parenthesized");
                    }
                } else if (current_.kind == TokenKind.slash) {
                    arm.kind = CasePatternKind.eggex;
                    auto start = current_.offset;
                    if (retain) {
                        SyntaxNode regex;
                        left = SyntaxNode.token("Arith_Slash", "/");
                        arm.regex = parseEggex(source_[start .. $], parserOptions_, &regex, left);
                        syntaxPatterns ~= regex;
                    } else arm.regex = parseEggex(source_[start .. $], parserOptions_);
                    // The Eggex parser has already consumed and validated
                    // the pattern. Rescanning it as shell words can reject
                    // valid escapes or treat a character as a delimiter.
                    lexer_.skipScalarExpansion(start + arm.regex.endOffset);
                    advance();
                    skipCaseNewlines();
                } else {
                    arm.kind = CasePatternKind.words;
                    while (true) {
                        SyntaxNode word;
                        arm.patterns ~= collectPatternWord(true, retain ? &word : null, true);
                        if (retain) syntaxPatterns ~= word;
                        skipCaseNewlines();
                        if (current_.kind != TokenKind.pipe) break;
                        advance();
                        skipCaseNewlines();
                        if (current_.kind == TokenKind.leftParen || current_.kind == TokenKind.slash)
                            throw new ParseError("Word case patterns cannot mix with expressions or Eggex");
                    }
                }
                if (sourceTokenTape_ !is null && current_.kind == TokenKind.leftBrace && !completeCommandWord(source_, current_))
                    throw new ParseError("Expected a separate opening brace after case pattern");
                if (sourceTokenTape_ !is null && arm.kind != CasePatternKind.words &&
                        current_.kind == TokenKind.leftBrace) {
                    sourceTokenTape_.expressionSpan(source_[patternStart .. current_.offset]);
                    // The expression parser reads the opening brace and
                    // following blanks before returning to command mode.
                    auto start = current_.offset + 1;
                    auto end = start;
                    while (end < source_.length && " \t".indexOf(source_[end]) >= 0) ++end;
                    if (end != start) sourceTokenTape_.expressionSpan(source_[start .. end]);
                }
                arm.body = collectBlock(false, previewArm);
                if (sourceTokenTape_ !is null) checkTokenBraceBody(arm.body);
                // Even unreachable bodies and patterns must have valid syntax.
                if (retain) {
                    SyntaxNode[] action;
                    parseNestedProgram(arm.body, attributeScope_, returnMode_, true, &action);
                    if (arm.kind == CasePatternKind.words) left = caseWordStart(syntaxPatterns);
                    syntaxArms ~= action.length ? syntaxCaseArm(left, syntaxCasePattern(arm.kind, syntaxPatterns),
                        SyntaxNode.token("Lit_LBrace", "{"), action, SyntaxNode.token("Lit_RBrace", "}")) : null;
                } else if (checkBodies) parseProgram(arm.body);
                arms ~= arm;
                nextCaseArm(lastBlockEnd_);
                if (previewArm && current_.kind == TokenKind.eof) parseProgram(arm.body);
            }
            if (sourceTokenTape_ !is null)
                sourceTokenTape_.token(source_[current_.offset .. current_.offset + 1], "Lit_RBrace");
            advance(); // }
        } catch (YshError error) {
            if (error.status == 2) throw error;
            throw new ParseError(error.msg);
        }
        if (retain) captureCaseSyntax(keyword, subjectSyntax, syntaxArms, false);
        if (!syntaxOnly_) executeCase(evaluateTestList(subjectSource, mem), arms, mem);
    }

    private void nextCaseArm(size_t afterBrace) {
        skipCaseNewlines();
        if (sourceTokenTape_ is null) return;
        // The standalone brace has already consumed horizontal shell
        // whitespace. NewlineOkForYshCase reads the rest in expression mode.
        while (afterBrace < current_.offset && " \t".indexOf(source_[afterBrace]) >= 0) ++afterBrace;
        if (afterBrace < current_.offset) sourceTokenTape_.expressionSpan(source_[afterBrace .. current_.offset]);
    }

    private static SyntaxNode caseWordStart(SyntaxNode[] words) {
        return words.length && words[0] !is null ? words[0].wordStart : null;
    }

    private static SyntaxNode syntaxCasePattern(CasePatternKind kind, SyntaxNode[] alternatives) {
        if (!completeSyntax(alternatives)) return null;
        final switch (kind) {
        case CasePatternKind.words:
            return SyntaxNode.record("pat.Words", [SyntaxField("words", SyntaxNode.array(alternatives))]);
        case CasePatternKind.expressions:
            return SyntaxNode.record("pat.YshExprs", [SyntaxField("exprs", SyntaxNode.array(alternatives))]);
        case CasePatternKind.otherwise:
            return SyntaxNode.record("pat.Else", []);
        case CasePatternKind.eggex:
            return alternatives[0];
        }
    }

    private static SyntaxNode syntaxCaseArm(SyntaxNode left, SyntaxNode pattern, SyntaxNode middle,
            SyntaxNode[] action, SyntaxNode right) {
        if (left is null || pattern is null || !completeSyntax(action)) return null;
        auto fields = [SyntaxField("left", left), SyntaxField("pattern", pattern),
            SyntaxField("middle", middle), SyntaxField("action", SyntaxNode.array(action))];
        if (right !is null) fields ~= SyntaxField("right", right);
        return SyntaxNode.record("CaseArm", fields);
    }

    private void captureCaseSyntax(Token keyword, SyntaxNode subject, SyntaxNode[] arms, bool legacy) {
        if (subject is null || !completeSyntax(arms)) return;
        auto match = legacy ? SyntaxNode.record("case_arg.Word", [SyntaxField("w", subject)]) :
            SyntaxNode.record("case_arg.YshExpr", [SyntaxField("e", subject)]);
        syntaxCommands_ ~= SyntaxNode.record("command.Case", [
            SyntaxField("case_kw", SyntaxNode.token("KW_Case", keyword.text)),
            SyntaxField("to_match", match),
            SyntaxField("arms_start", legacy ? SyntaxNode.token("KW_In", "in") : SyntaxNode.token("Lit_LBrace", "{")),
            SyntaxField("arms", SyntaxNode.array(arms)),
            SyntaxField("arms_end", legacy ? SyntaxNode.token("KW_Esac", "esac") : SyntaxNode.token("Lit_RBrace", "}")),
        ]);
    }

    private void executeCase(Value subject, CaseArm[] arms, Memory mem) {
        int status;
        bool fallThrough;
        foreach (arm; arms) {
            bool selected = fallThrough;
            if (!fallThrough) {
                final switch (arm.kind) {
            case CasePatternKind.otherwise: selected = true; break;
            case CasePatternKind.expressions:
                foreach (pattern; arm.patterns) {
                    if (exactlyEqual(evaluate(pattern, mem), subject)) { selected = true; break; }
                }
                break;
            case CasePatternKind.words:
                if (subject.kind != ValueKind.stringValue) break;
                foreach (pattern; arm.patterns) {
                    auto parser = new ProgramParser(pattern, false, returnMode_, true,
                        parserOptions_, null, false, multiline_, &spliceSyntax_);
                    auto word = parser.readScalarWord(mem, true, false, false, null, false, null,
                        TildeMode.literal);
                    if (matchesShellPattern(word, subject.stringValue, mem.options.get("nocasematch"))) {
                        selected = true;
                        break;
                    }
                }
                break;
            case CasePatternKind.eggex: selected = arm.regex.matches(subject, mem); break;
                }
            }
            if (selected) {
                executeProgram(arm.body, mem);
                status = mem.lastStatus;
                if (arm.terminator == CaseTerminator.stop) return;
            }
            fallThrough = selected && arm.terminator == CaseTerminator.fallThrough;
        }
        // Pattern substitutions may change $?. They do not replace the
        // status of the last selected action (or zero when none matched).
        mem.lastStatus = status;
    }

    private string collectPatternWord(bool pattern = true, SyntaxNode* syntax = null, bool shellCase = false) {
        auto start = current_.offset;
        auto previousMode = syntaxOnly_;
        syntaxOnly_ = true;
        scope (exit) syntaxOnly_ = previousMode;
        BraceWordPart[] parts;
        const inspect = shellCase && sourceTokenTape_ !is null;
        size_t end;
        readScalarWord(null, pattern, false, false, syntax !is null || inspect ? &parts : null,
            false, inspect ? &end : null);
        if (inspect) {
            if (!pattern && parserOptions_ !is null && parserOptions_.get("no_parse_bare_word")) {
                bool bare = true;
                foreach (part; parts) {
                    const k = part.token.kind;
                    if (k == TokenKind.charValue || k == TokenKind.stringValue || k == TokenKind.doubleQuoted ||
                            k == TokenKind.dollar || k == TokenKind.backtickSubstitution ||
                            k == TokenKind.extendedGlobOpen || isProcessSubstitution(k)) {
                        bare = false;
                        break;
                    }
                }
                if (bare) {
                    auto error = new ParseError("This is a constant string.  You may want a variable like $x (no_parse_bare_word)");
                    error.locate(source_, start, end - start);
                    throw error;
                }
            }
            sourceTokenTape_.word(source_[start .. end], parts);
        }
        if (syntax !is null) {
            import yshd.syntax_tree : SyntaxWordMode;
            *syntax = syntaxWord(parts, &syntaxCapture, SyntaxTilde.literal, SyntaxWordMode.literalBraces);
        }
        return source_[start .. current_.offset];
    }

    private void parseOldCase(Memory mem, Token keyword, bool retain, bool checkBodies) {
        string subjectSource;
        CaseArm[] arms;
        SyntaxNode subjectSyntax;
        SyntaxNode[] syntaxArms;
        bool missingTerminator;
        try {
            if (sourceTokenTape_ !is null)
                sourceTokenTape_.token(source_[keyword.offset .. keyword.offset + keyword.text.length], "KW_Case");
            subjectSource = collectPatternWord(false, retain ? &subjectSyntax : null, true);
            skipCaseNewlines();
            lexer_.retainedCasePattern = true;
            scope (exit) lexer_.retainedCasePattern = false;
            if (sourceRewrite_ !is null && current_.kind == TokenKind.inKeyword)
                sourceRewrite_.replace(source_, keyword.offset + keyword.text.length, current_.offset + current_.text.length,
                    rewriteCaseSubject(subjectSource));
            if (current_.kind == TokenKind.inKeyword) recordKeyword();
            require(TokenKind.inKeyword, "in");
            skipCaseNewlines();
            while (current_.kind != TokenKind.esacKeyword) {
                if (current_.kind == TokenKind.eof) throw new ParseError("Unterminated old case statement");
                CaseArm arm;
                arm.kind = CasePatternKind.words;
                const hasParen = current_.kind == TokenKind.leftParen;
                if (hasParen) {
                    if (sourceTokenTape_ !is null)
                        sourceTokenTape_.token(source_[current_.offset .. current_.offset + 1], "Op_LParen");
                    advance();
                }
                SyntaxNode[] syntaxPatterns;
                while (true) {
                    SyntaxNode word;
                    auto pattern = collectPatternWord(true, retain ? &word : null, true);
                    if (retain) syntaxPatterns ~= word;
                    // An isolated brace is a word in this grammar. Keep it
                    // literal when we reparse this retained pattern later.
                    auto spelling = strip(pattern);
                    if (spelling == "{" || spelling == "}") pattern = "\\" ~ spelling;
                    arm.patterns ~= pattern;
                    if (current_.kind != TokenKind.pipe) break;
                    advance();
                }
                lexer_.retainedCasePattern = false;
                if (sourceRewrite_ !is null && current_.kind == TokenKind.rightParen)
                    sourceRewrite_.replace(source_, current_.offset, current_.offset + 1, " {");
                if (sourceTokenTape_ !is null && current_.kind == TokenKind.rightParen)
                    sourceTokenTape_.token(source_[current_.offset .. current_.offset + 1], "Right_CasePat");
                require(TokenKind.rightParen, ")");
                skipCaseNewlines();
                arm.body = collectOldCaseBody();
                SyntaxNode[] action;
                if (retain) parseNestedProgram(arm.body, attributeScope_, returnMode_, true, &action);
                else if (checkBodies) parseProgram(arm.body);
                lexer_.retainedCasePattern = true;
                SyntaxNode right;
                if (current_.kind == TokenKind.semicolon) {
                    auto offset = current_.offset;
                    size_t length = 2;
                    advance();
                    if (current_.offset != offset + 1)
                        throw new ParseError("Expected ;; or ;& after old case arm");
                    if (current_.kind == TokenKind.amp) {
                        arm.terminator = CaseTerminator.fallThrough;
                        advance();
                    } else {
                        require(TokenKind.semicolon, ";;");
                        if (current_.kind == TokenKind.amp && current_.offset == offset + 2) {
                            arm.terminator = CaseTerminator.retest;
                            length = 3;
                            advance();
                        }
                    }
                    if (sourceRewrite_ !is null) sourceRewrite_.replace(source_, offset, offset + length, "}");
                    if (retain || sourceTokenTape_ !is null) {
                        string id;
                        final switch (arm.terminator) {
                        case CaseTerminator.stop: id = "Op_DSemi"; break;
                        case CaseTerminator.fallThrough: id = "Op_SemiAmp"; break;
                        case CaseTerminator.retest: id = "Op_DSemiAmp"; break;
                        }
                        auto spelling = source_[offset .. offset + length];
                        if (retain) right = SyntaxNode.token(id, spelling);
                        if (sourceTokenTape_ !is null) sourceTokenTape_.token(spelling, id);
                    }
                } else if (current_.kind != TokenKind.esacKeyword) {
                    throw new ParseError("Expected ;; or esac after old case arm");
                } else {
                    missingTerminator = true;
                }
                if (retain) {
                    auto left = hasParen ? SyntaxNode.token("Op_LParen", "(") : caseWordStart(syntaxPatterns);
                    syntaxArms ~= syntaxCaseArm(left, syntaxCasePattern(arm.kind, syntaxPatterns),
                        SyntaxNode.token("Right_CasePat", ")"), action, right);
                }
                arms ~= arm;
                skipCaseNewlines();
            }
            lexer_.retainedCasePattern = false;
            if (sourceRewrite_ !is null)
                sourceRewrite_.replace(source_, current_.offset, current_.offset + current_.text.length,
                    missingTerminator ? "}\n}" : "}");
            recordKeyword();
            advance();
        } catch (YshError error) {
            if (error.status == 2) throw error;
            throw new ParseError(error.msg);
        }
        if (retain) captureCaseSyntax(keyword, subjectSyntax, syntaxArms, true);
        if (!syntaxOnly_) {
            auto parser = new ProgramParser(subjectSource);
            auto subject = parser.readScalarWord(mem, false, false, false, null, false, null,
                TildeMode.literal).text();
            executeCase(Value.str(subject), arms, mem);
        }
    }

    private string rewriteCaseSubject(string subject) {
        if (!subject.length) return "{";
        if (subject[0] == '"') {
            auto lexer = new Lexer(subject);
            auto first = lexer.next();
            if (first.kind != TokenKind.doubleQuoted) return "{";
            QuotedRewritePart[] parts;
            evaluateDoubleQuoted(first.text, null, QuoteContext.doubleQuoted, null, &parts);
            if (parts.length != 1 || parts[0].kind != QuotedRewriteKind.simple ||
                    parts[0].start != 0 || parts[0].end != first.text.length) return "{";
            subject = first.text;
        }
        if (subject.length < 2 || subject[0] != '$') return "{";
        auto first = subject[1];
        if (asciiIdentifierStart(first)) {
            size_t end = 2;
            while (end < subject.length && asciiIdentifierContinue(subject[end])) ++end;
            return " (" ~ subject[1 .. end] ~ ") {";
        }
        if (first >= '0' && first <= '9') return " (" ~ subject[1 .. 2] ~ ") {";
        if ("@*#?$!-".indexOf(first) >= 0) return " (" ~ subject[0 .. 2] ~ ") {";
        return "{";
    }

    private string collectOldCaseBody() {
        auto start = current_.offset;
        int depth;
        bool commandStart = true;
        while (current_.kind != TokenKind.eof) {
            if (depth == 0) {
                if (commandStart && current_.kind == TokenKind.esacKeyword) break;
                if (current_.kind == TokenKind.semicolon) {
                    auto next = lexer_.peek(&spliceSyntax_);
                    if (next.offset == current_.offset + 1 &&
                            (next.kind == TokenKind.semicolon || next.kind == TokenKind.amp)) break;
                }
                if (commandStart && current_.kind == TokenKind.caseKeyword) {
                    // Let the structural parser consume nested case syntax;
                    // its pattern ')' is not a command grouping delimiter.
                    scanCase();
                    commandStart = false;
                    continue;
                }
            }
            auto kind = current_.kind;
            adjustDepth(depth, current_);
            advance();
            commandStart = isEndStatement(kind) || isPipelineOperator(kind) ||
                kind == TokenKind.andIf || kind == TokenKind.orIf;
        }
        return source_[start .. current_.offset];
    }

    private void skipCaseNewlines() {
        while (current_.kind == TokenKind.newline) advance();
    }

    private void parseIf(Memory mem) {
        auto command = parseIfCommand();
        if (retainSyntaxTree_) captureIfSyntax(command);
        else {
            for (auto arm = command; arm !is null; arm = arm.elseIf) {
                if (arm.expressionCondition) validateTestList(arm.conditionSource);
                else parseProgram(arm.conditionSource);
                parseProgram(arm.thenSource);
                if (arm.hasElse && arm.elseIf is null) parseProgram(arm.elseSource);
            }
        }
        if (syntaxOnly_) return;
        while (command !is null) {
            bool selected;
            if (command.expressionCondition) {
                selected = toBool(evaluateTestList(command.conditionSource, mem));
            } else {
                executeShellCondition(command.conditionSource, mem, true);
                selected = mem.lastStatus == 0;
            }
            if (selected) {
                executeProgram(command.thenSource, mem);
                return;
            }
            if (command.elseIf !is null) {
                command = command.elseIf;
                continue;
            }
            if (command.hasElse) {
                executeProgram(command.elseSource, mem);
            } else {
                mem.lastStatus = 0;
            }
            return;
        }
    }

    private void captureIfSyntax(IfCommand command) {
        auto ifKeyword = SyntaxNode.token("KW_If", command.keyword.text);
        ifKeyword.trackIdentity = true;
        SyntaxNode[] arms, elseAction;
        bool supported = true;
        bool legacyElse;
        for (auto arm = command; arm !is null; arm = arm.elseIf) {
            SyntaxNode condition;
            if (arm.expressionCondition) {
                auto expression = syntaxExpression(arm.conditionSource);
                if (expression !is null)
                    condition = SyntaxNode.record("condition.YshExpr", [SyntaxField("e", expression)]);
            } else {
                auto children = parseSyntaxFragment(arm.conditionSource, false, variableChecker_);
                if (completeSyntax(children)) condition = SyntaxNode.group("List_of_command", children);
            }
            auto action = parseSyntaxFragment(arm.thenSource, false, variableChecker_);
            if (arm.hasElse && arm.elseIf is null) {
                elseAction = parseSyntaxFragment(arm.elseSource, false, variableChecker_);
                legacyElse = arm.legacySyntax;
                if (!elseAction.length) supported = false;
            }
            if (condition is null || !action.length || !completeSyntax(action) || arm.legacySyntax != command.legacySyntax ||
                    (arm !is command && arm.keyword.kind != TokenKind.elifKeyword)) {
                supported = false;
                continue;
            }
            auto keyword = arm is command ? ifKeyword : SyntaxNode.token("KW_Elif", arm.keyword.text);
            auto fields = [SyntaxField("keyword", keyword), SyntaxField("cond", condition)];
            SyntaxNode thenKeyword;
            if (arm.legacySyntax) {
                thenKeyword = SyntaxNode.token("KW_Then", "then");
                thenKeyword.trackIdentity = true;
                fields ~= SyntaxField("then_kw", thenKeyword);
            }
            fields ~= SyntaxField("action", SyntaxNode.array(action));
            if (thenKeyword !is null) fields ~= SyntaxField("then_tok", thenKeyword);
            arms ~= SyntaxNode.record("IfArm", fields);
        }
        if (!supported || !completeSyntax(elseAction)) return;
        auto fields = [SyntaxField("if_kw", ifKeyword), SyntaxField("arms", SyntaxNode.array(arms))];
        if (legacyElse) fields ~= SyntaxField("else_kw", SyntaxNode.token("KW_Else", "else"));
        fields ~= SyntaxField("else_action", SyntaxNode.array(elseAction));
        if (command.legacySyntax) fields ~= SyntaxField("fi_kw", SyntaxNode.token("KW_Fi", "fi"));
        syntaxCommands_ ~= SyntaxNode.record("command.If", fields);
    }

    private void recordKeyword() {
        if (sourceTokenTape_ is null) return;
        auto spelling = source_[current_.offset .. current_.offset + current_.text.length];
        sourceTokenTape_.token(spelling, literalId(spelling));
    }

    private IfCommand parseIfCommand(bool laterArm = false) {
        if (current_.kind != TokenKind.ifKeyword &&
                current_.kind != TokenKind.elifKeyword) {
            throw new YshError(format(
                "expected 'if' or 'elif' at byte %s", current_.offset));
        }
        if (sourceRewrite_ !is null && laterArm)
            sourceRewrite_.replace(source_, current_.offset, current_.offset, "} ");
        auto command = new IfCommand();
        command.keyword = current_;
        recordKeyword();
        advance();
        command.expressionCondition = current_.kind == TokenKind.leftParen &&
            (parserOptions_ is null || parserOptions_.get("parse_paren")) &&
            !(current_.offset + 1 < source_.length && source_[current_.offset + 1] == '(');
        if (command.expressionCondition) {
            command.conditionSource = collectParenthesizedExpression();
            command.legacySyntax = atRawWord("then");
            if (!command.legacySyntax && (parserOptions_ !is null && !parserOptions_.get("parse_brace")))
                throw new ParseError("Expected then");
        } else command.conditionSource = collectIfCondition(command.legacySyntax);
        if (command.legacySyntax) {
            if (!atRawWord("then")) throw new ParseError("Expected then");
            if (sourceRewrite_ !is null) {
                auto semicolon = singleRewriteSentenceEnd(command.conditionSource);
                if (semicolon != size_t.max)
                    sourceRewrite_.replace(command.conditionSource, semicolon, semicolon + 1, "");
                sourceRewrite_.replace(source_, current_.offset, current_.offset + 4, "{");
            }
            recordKeyword();
            consumeRawWord("then");
            command.thenSource = collectLegacyIfBody();
            if (current_.kind == TokenKind.elifKeyword) {
                command.hasElse = true;
                command.elseIf = parseIfCommand(true);
                if (!command.elseIf.legacySyntax) throw new ParseError("Expected retained elif/then syntax");
                return command;
            }
            if (current_.kind == TokenKind.elseKeyword) {
                if (sourceRewrite_ !is null)
                    sourceRewrite_.replace(source_, current_.offset, current_.offset + 4, "} else {");
                recordKeyword();
                advance();
                command.hasElse = true;
                command.elseSource = collectLegacyIfBody();
            }
            if (current_.kind != TokenKind.name || current_.text != "fi" || !completeCommandWord(source_, current_))
                throw new ParseError("Expected fi");
            lastCompoundEnd_ = current_.offset + 2;
            if (sourceRewrite_ !is null)
                sourceRewrite_.replace(source_, current_.offset, lastCompoundEnd_, "}");
            recordKeyword();
            consumeRawWord("fi");
            return command;
        }
        if (sourceRewrite_ !is null)
            sourceRewrite_.unsupported(source_, current_.offset, "a brace-style if statement");
        command.thenSource = collectBlock();
        lastCompoundEnd_ = lastBlockEnd_;

        // A newline or semicolon after } ends the brace-style if.
        if (current_.kind == TokenKind.elifKeyword) {
            command.hasElse = true;
            command.elseIf = parseIfCommand();
        } else if (current_.kind == TokenKind.elseKeyword) {
            recordKeyword();
            advance();
            command.hasElse = true;
            if (current_.kind == TokenKind.ifKeyword) {
                command.elseIf = parseIfCommand();
            } else {
                command.elseSource = collectBlock();
                lastCompoundEnd_ = lastBlockEnd_;
            }
        }
        return command;
    }

    private void moveTo(size_t offset, HereDocument[] pendingDocuments = []) {
        // A parser jump over a command on a shared header must not reset
        // the body cursor for later redirects on the same physical line.
        HereDocument[] earlier;
        foreach (document; lexer_.hereDocuments) {
            if (document.operatorOffset < offset && offset < document.bodyStart &&
                    (!pendingDocuments.length || document.operatorOffset < pendingDocuments[0].operatorOffset))
                earlier ~= document;
        }
        if (earlier.length) {
            sort!((a, b) => a.operatorOffset < b.operatorOffset)(earlier);
            pendingDocuments = earlier ~ pendingDocuments;
        }
        lexer_ = new Lexer(source_, true, offset, true, parserOptions_, pendingDocuments,
            0, lexer_.extendedGlobEnabled, ParameterWordMode.none, documentPreview_, hereDocumentPolicy_);
        lexer_.multiline = multiline_;
        lexer_.captureBoundaries = captureBoundaries_;
        advance();
    }

    // A condition or loop body can end before its here-documents are
    // physically read. Keep the body with the nested program and let
    // the outer lexer skip the original bytes once, at the newline.
    private string retainedFragment(size_t start, size_t end, CommandScanner scanner) {
        auto fragment = commandFragment(start, 0, end, scanner);
        movePastFragment(start, end, scanner);
        return fragment;
    }

    private void movePastFragment(size_t start, size_t end, CommandScanner scanner) {
        HereDocument[] pending;
        foreach (offset, doc; scanner.documents())
            if (offset < end && doc.endOffset > end) pending ~= doc;
        sort!((a, b) => a.operatorOffset < b.operatorOffset)(pending);
        moveTo(start + end, shiftedDocuments(pending, start));
    }

    private string collectIfCondition(out bool legacy, string keyword = "then") {
        auto start = current_.offset;
        auto scanner = new CommandScanner(source_[start .. $], returnMode_, parserOptions_, multiline_, false, 0,
            &spliceSyntax_, trackSyntaxCursor_ ? &scannedSyntax_ : null, start, documentPreview_, hereDocumentPolicy_);
        int depth;
        bool commandStart = true;
        bool afterBraceGroup;
        auto closingKeyword = keyword == "then" ? "fi" : "done";
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof) throw new ParseError("Unterminated if condition");
            if (!depth && commandStart && token.text == closingKeyword &&
                    token.kind == TokenKind.name && completeCommandWord(source_[start .. $], token))
                throw new ParseError("Expected " ~ keyword ~ " before " ~ closingKeyword);
            if (!depth && !commandStart && token.kind == TokenKind.leftBrace &&
                    (parserOptions_ is null || parserOptions_.get("parse_brace"))) {
                auto result = strip(source_[start .. start + token.offset]);
                if (!result.length) throw new ParseError("Empty if condition");
                legacy = false;
                moveTo(start + token.offset);
                return result;
            }
            if (!depth && (commandStart || afterBraceGroup) &&
                    token.kind == TokenKind.name && token.text == keyword) {
                auto result = strip(retainedFragment(start, token.offset, scanner));
                if (!result.length) throw new ParseError("Empty if condition");
                auto content = new Lexer(result, true, 0, true, parserOptions_);
                Token first;
                do { first = content.next(); } while (first.kind == TokenKind.newline || first.kind == TokenKind.semicolon);
                if (first.kind == TokenKind.eof) throw new ParseError("Empty if condition");
                legacy = true;
                return result;
            }
            adjustDepth(depth, token);
            afterBraceGroup = !depth && token.kind == TokenKind.rightBrace;
            commandStart = token.kind == TokenKind.newline || token.kind == TokenKind.semicolon ||
                token.kind == TokenKind.andIf || token.kind == TokenKind.orIf || isPipelineOperator(token.kind);
        }
    }

    private string collectLegacyIfBody() {
        while (current_.kind == TokenKind.newline) advance();
        auto start = current_.offset;
        auto scanner = commandScannerAt(start);
        int depth;
        bool commandStart = true;
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof) throw new ParseError("Unterminated retained if statement");
            if (!depth && commandStart && (token.kind == TokenKind.elifKeyword || token.kind == TokenKind.elseKeyword ||
                    (token.kind == TokenKind.name && token.text == "fi"))) {
                auto result = retainedFragment(start, token.offset, scanner);
                auto content = new Lexer(result, true, 0, true, parserOptions_);
                Token first;
                do { first = content.next(); } while (first.kind == TokenKind.newline);
                if (first.kind == TokenKind.semicolon) throw new ParseError("Unexpected semicolon in if body");
                return result;
            }
            adjustDepth(depth, token);
            commandStart = token.kind == TokenKind.newline || token.kind == TokenKind.semicolon ||
                token.kind == TokenKind.andIf || token.kind == TokenKind.orIf || isPipelineOperator(token.kind);
        }
    }

    private bool atConditionalEnd() {
        if (current_.text == "⟧") Lexer.checkKeySuffix(source_, current_.offset + current_.text.length);
        if (atGreaseConditionalBracket(source_, current_, "⟧")) return true;
        if (current_.kind != TokenKind.rightBracket) return false;
        auto next = lexer_.peek(&spliceSyntax_);
        return next.kind == TokenKind.rightBracket && next.offset == current_.offset + 1;
    }

    private string collectConditionalWord(bool regex = false, SyntaxNode* syntax = null) {
        while (current_.kind == TokenKind.newline) advance();
        const kind = current_.kind;
        if (isEndStatement(kind) || kind == TokenKind.andIf || kind == TokenKind.orIf ||
                (!regex && (kind == TokenKind.less || kind == TokenKind.greater ||
                    kind == TokenKind.leftParen || kind == TokenKind.rightParen))) {
            auto error = new ParseError("Expected conditional operand");
            error.locate(source_, current_.offset);
            throw error;
        }
        auto start = current_.offset;
        BraceWordPart[] parts;
        size_t end;
        readConditionalOperand(null, regex, syntax !is null || sourceTokenTape_ !is null ? &parts : null, &end);
        if (sourceTokenTape_ !is null) sourceTokenTape_.conditionalWord(source_[start .. end], parts, regex);
        if (syntax !is null) *syntax = syntaxConditionalWord(parts, &syntaxCapture, regex);
        return strip(source_[start .. current_.offset]);
    }

    private ParseError conditionalClosingError(size_t offset) {
        auto error = new ParseError("Expected ]]");
        error.locate(source_, offset);
        return error;
    }

    private ShellWord readConditionalOperand(Memory mem, bool regex, BraceWordPart[]* sourceParts = null,
            size_t* sourceEnd = null) {
        if (!regex && spliceSyntax_.enabled && current_.kind == TokenKind.at &&
                lexer_.canOpenLeadingAtExtendedGlob) {
            auto values = parseArraySplice(mem, sourceEnd);
            if (!syntaxOnly_ && mem.options.get("strict_array"))
                throw new FatalRuntimeError("This word should yield a string, but it contains an array");
            ShellWord word;
            word.append(values.join(" "), false);
            return word;
        }
        const strict = !syntaxOnly_ && mem.options.get("strict_array");
        auto word = readScalarWord(mem, true, regex, true, sourceParts, strict, sourceEnd);
        if (strict && word.hasArray)
            throw new FatalRuntimeError("This word should yield a string, but it contains an array");
        return word;
    }

    private void recordConditionalOperator(string spelling, string id) {
        if (sourceTokenTape_ !is null)
            sourceTokenTape_.token(source_[current_.offset .. current_.offset + spelling.length], id);
    }

    private static SyntaxNode syntaxConditionalChain(string label, SyntaxNode[] operands) {
        if (!completeSyntax(operands)) return null;
        // The reference records right recursion even though evaluation of
        // identical adjacent operators can use a left-associated chain.
        auto right = operands[$ - 1];
        foreach_reverse (left; operands[0 .. $ - 1])
            right = SyntaxNode.record(label, [SyntaxField("left", left), SyntaxField("right", right)]);
        return right;
    }

    private ShellCondition parseConditionOr() {
        auto node = parseConditionAnd();
        SyntaxNode[] operands;
        if (retainSyntaxTree_) operands ~= node.syntax;
        while (current_.kind == TokenKind.orIf || atRawWord("-o")) {
            if (current_.kind == TokenKind.orIf) advance();
            else {
                recordConditionalOperator("-o", conditionalOperatorId("-o"));
                consumeRawWord("-o");
            }
            auto combined = new ShellCondition(ConditionKind.disjunction);
            combined.first = node;
            combined.second = parseConditionAnd();
            if (retainSyntaxTree_) operands ~= combined.second.syntax;
            node = combined;
        }
        if (operands.length > 1) node.syntax = syntaxConditionalChain("bool_expr.LogicalOr", operands);
        return node;
    }

    private ShellCondition parseConditionAnd() {
        auto node = parseConditionPrimary();
        SyntaxNode[] operands;
        if (retainSyntaxTree_) operands ~= node.syntax;
        while (current_.kind == TokenKind.newline) advance();
        while (current_.kind == TokenKind.andIf || atRawWord("-a")) {
            if (current_.kind == TokenKind.andIf) advance();
            else {
                recordConditionalOperator("-a", conditionalOperatorId("-a"));
                consumeRawWord("-a");
            }
            auto combined = new ShellCondition(ConditionKind.conjunction);
            combined.first = node;
            combined.second = parseConditionPrimary();
            if (retainSyntaxTree_) operands ~= combined.second.syntax;
            node = combined;
            while (current_.kind == TokenKind.newline) advance();
        }
        if (operands.length > 1) node.syntax = syntaxConditionalChain("bool_expr.LogicalAnd", operands);
        return node;
    }

    private ShellCondition parseConditionPrimary(bool allowNegation = true) {
        while (current_.kind == TokenKind.newline) advance();
        if (allowNegation && current_.kind == TokenKind.bang && atRawWord(current_.text)) {
            recordConditionalOperator(current_.text, "KW_Bang");
            advance();
            auto node = new ShellCondition(ConditionKind.negate);
            node.first = parseConditionPrimary(false);
            if (node.first.syntax !is null)
                node.syntax = SyntaxNode.record("bool_expr.LogicalNot", [SyntaxField("child", node.first.syntax)]);
            return node;
        }
        if (current_.kind == TokenKind.leftParen) {
            recordConditionalOperator("(", "Op_LParen");
            advance();
            auto node = parseConditionOr();
            if (current_.kind != TokenKind.rightParen) throw new ParseError("Expected ) in conditional");
            recordConditionalOperator(")", "Op_RParen");
            advance();
            return node;
        }
        SyntaxNode left;
        auto word = collectConditionalWord(false, retainSyntaxTree_ ? &left : null);
        if (current_.kind == TokenKind.less || current_.kind == TokenKind.greater ||
                current_.kind == TokenKind.lessEqual || current_.kind == TokenKind.greaterEqual) {
            auto operation = current_.text[0 .. 1];
            recordConditionalOperator(operation, conditionalOperatorId(operation));
            if (current_.text.length == 2) lexer_.rereadConditionalEquals();
            advance();
            return parseConditionBinary(word, left, operation);
        }
        foreach (operation; ["=~", "==", "!=", "=", "-eq", "-ne", "-lt", "-le", "-gt", "-ge"] ~ fileBinaryOperators) {
            if (!atRawWord(operation)) continue;
            auto extendedGlob = lexer_.extendedGlobEnabled;
            if (operation == "=~") lexer_.extendedGlobEnabled = false;
            scope (exit) lexer_.extendedGlobEnabled = extendedGlob;
            recordConditionalOperator(operation, conditionalOperatorId(operation));
            consumeRawWord(operation);
            return parseConditionBinary(word, left, operation);
        }
        // The next word can select a binary test even when the left operand
        // has the spelling of a unary operator, as in [[ -n == -n ]].
        foreach (operation; unaryTestOperators) {
            if (word != operation) continue;
            auto node = new ShellCondition(ConditionKind.unary);
            node.operation = operation;
            SyntaxNode child;
            node.firstWord = collectConditionalWord(false, retainSyntaxTree_ ? &child : null);
            if (child !is null) node.syntax = SyntaxNode.record("bool_expr.Unary", [
                SyntaxField("op_id", SyntaxNode.leaf(conditionalOperatorId(operation))), SyntaxField("child", child),
            ]);
            return node;
        }
        auto node = new ShellCondition(ConditionKind.word);
        node.firstWord = word;
        if (left !is null) node.syntax = SyntaxNode.record("bool_expr.WordTest", [SyntaxField("w", left)]);
        return node;
    }

    private ShellCondition parseConditionBinary(string word, SyntaxNode left, string operation) {
        SyntaxNode right;
        auto node = new ShellCondition(ConditionKind.binary);
        node.operation = operation;
        node.firstWord = word;
        node.secondWord = collectConditionalWord(operation == "=~", retainSyntaxTree_ ? &right : null);
        if (left !is null && right !is null) node.syntax = SyntaxNode.record("bool_expr.Binary", [
            SyntaxField("op_id", SyntaxNode.leaf(conditionalOperatorId(operation))),
            SyntaxField("left", left), SyntaxField("right", right),
        ]);
        return node;
    }

    private void parseDoubleBracket(Memory mem) {
        auto first = current_.offset;
        bool grease = atGreaseConditionalBracket(source_, current_, "⟦");
        if (!grease && (first + 1 >= source_.length || source_[first + 1] != '[')) {
            if (syntaxOnly_) parseCommandWords(true, false, retainSyntaxTree_);
            else parseCommandInvocation(mem);
            return;
        }
        const opener = grease ? "⟦" : "[[";
        if (parserOptions_ !is null && parserOptions_.get("no_parse_dbracket")) {
            auto error = new ParseError("Bash [[ not allowed in YSH (no_parse_dbracket)");
            error.locate(source_, first, opener.length);
            throw error;
        }
        recordConditionalOperator(opener, "KW_DLeftBracket");
        if (grease) {
            // The Unicode opener is a whole shell word. It has no bracket
            // boundary in the word lexer, so enter the conditional without
            // treating its operators as here-document redirects.
            lexer_ = lexer_.restartAtConditionalBoundary(first + opener.length, false);
            advance();
        } else {
            advance();
            if (current_.kind != TokenKind.leftBracket || current_.offset != first + 1)
                throw new ParseError("Expected [[");
            advance();
        }
        bool previousSyntax = syntaxOnly_;
        syntaxOnly_ = true;
        scope (exit) syntaxOnly_ = previousSyntax;
        auto condition = parseConditionOr();
        if (!atConditionalEnd()) throw conditionalClosingError(current_.offset);
        const closer = current_.kind == TokenKind.name ? "⟧" : "]]";
        recordConditionalOperator(closer, "Lit_DRightBracket");
        auto end = current_.offset + closer.length;
        lastCompoundEnd_ = end;
        if (end < source_.length && (source_[end] == '<' || source_[end] == '>'))
            throw new ParseError("Expected a space before redirect following conditional");
        // ERE bracket expressions have their own grammar. Finish the command
        // lexical context instead of carrying their delimiter counts onward.
        lexer_ = lexer_.restartAtConditionalBoundary(end);
        advance();
        if (condition.syntax !is null) syntaxCommands_ ~= SyntaxNode.record("command.DBracket", [
            SyntaxField("left", SyntaxNode.token("KW_DLeftBracket", opener)),
            SyntaxField("expr", condition.syntax),
            SyntaxField("right", SyntaxNode.token("Lit_DRightBracket", closer)),
        ]);
        if (previousSyntax) return;
        mem.trace.sourceCode(source_[first .. end], mem);
        mem.lastStatus = condition.eval(mem, &spliceSyntax_) ? 0 : 1;
    }

    private string collectDoBody() {
        while (current_.kind == TokenKind.newline) advance();
        auto start = current_.offset;
        auto scanner = commandScannerAt(start);
        int depth;
        bool commandStart = true;
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof) {
                if (historyTrail_ !is null && historyTrail_.completing)
                    parseHistoryFragment(source_[start .. $], start, returnMode_, attributeScope_, multiline_);
                throw new ParseError("Unterminated do/done loop");
            }
            if (!depth && commandStart && token.kind == TokenKind.name && token.text == "done") {
                auto body = retainedFragment(start, token.offset, scanner);
                auto content = new Lexer(body, true, 0, true, parserOptions_);
                Token first;
                do { first = content.next(); } while (first.kind == TokenKind.newline);
                if (first.kind == TokenKind.semicolon) throw new ParseError("Unexpected semicolon in loop body");
                lastCompoundEnd_ = current_.offset + 4;
                recordKeyword();
                consumeRawWord("done");
                return body;
            }
            adjustDepth(depth, token);
            commandStart = token.kind == TokenKind.newline || token.kind == TokenKind.semicolon ||
                token.kind == TokenKind.andIf || token.kind == TokenKind.orIf || isPipelineOperator(token.kind);
        }
    }

    private WhileCommand parseWhileCommand() {
        WhileCommand command;
        command.negated = current_.text == "until";
        recordKeyword();
        advance();
        bool legacy;
        command.expressionCondition = current_.kind == TokenKind.leftParen &&
            (parserOptions_ is null || parserOptions_.get("parse_paren")) &&
            !(current_.offset + 1 < source_.length && source_[current_.offset + 1] == '(');
        if (command.expressionCondition) {
            command.conditionSource = collectParenthesizedExpression();
            legacy = atRawWord("do");
            if (!legacy && (parserOptions_ !is null && !parserOptions_.get("parse_brace")))
                throw new ParseError("Expected do");
        } else command.conditionSource = collectIfCondition(legacy, "do");
        command.legacySyntax = legacy;
        if (legacy) {
            command.braceStart = current_.offset;
            recordKeyword();
            consumeRawWord("do");
            command.bodySource = collectDoBody();
        } else {
            command.braceStart = current_.offset;
            command.bodySource = collectBlock();
            lastCompoundEnd_ = lastBlockEnd_;
        }
        return command;
    }

    private void parseWhile(Memory mem) {
        auto keyword = current_;
        auto command = parseWhileCommand();
        auto conditionSource = command.conditionSource;
        auto bodySource = command.bodySource;
        bool expressionCondition = command.expressionCondition;
        if (sourceRewrite_ !is null) {
            if (command.negated)
                sourceRewrite_.replace(source_, keyword.offset, keyword.offset + keyword.text.length, "while !");
            if (expressionCondition) validateTestList(conditionSource);
            else {
                auto semicolon = singleRewriteSentenceEnd(conditionSource);
                if (semicolon == size_t.max) parseNestedProgram(conditionSource, attributeScope_, returnMode_, false);
                else {
                    parseProgram(conditionSource);
                    // The reference skips trivia preceding the condition terminator.
                    auto start = semicolon;
                    while (start && " \t\r".indexOf(conditionSource[start - 1]) >= 0) --start;
                    sourceRewrite_.replace(conditionSource, start, semicolon + 1, "");
                }
            }
            if (command.legacySyntax) rewriteDoGroup(command.braceStart);
            else sourceRewrite_.replace(source_, command.braceStart, command.braceStart + 1, "do {");
            parseProgram(bodySource);
        } else if (retainSyntaxTree_) captureWhileSyntax(keyword, command);
        else {
            if (expressionCondition) validateTestList(conditionSource);
            else parseProgram(conditionSource);
            parseProgram(bodySource);
        }
        if (syntaxOnly_) return;
        int bodyStatus;
        mem.enterLoop();
        scope (exit) mem.leaveLoop();
        while (true) {
            try {
                bool selected;
                if (expressionCondition) {
                    selected = toBool(evaluateTestList(conditionSource, mem));
                } else {
                    executeShellCondition(conditionSource, mem, true);
                    selected = mem.lastStatus == 0;
                }
                if (command.negated) selected = !selected;
                if (!selected) break;
                executeProgram(bodySource, mem);
                bodyStatus = mem.lastStatus;
            } catch (LoopControl control) {
                if (control.levels > 1) {
                    --control.levels;
                    throw control;
                }
                bodyStatus = 0;
                if (control.shouldBreak) break;
            }
        }
        mem.lastStatus = bodyStatus;
    }

    private SyntaxNode parseSyntaxBraceGroup(string source) {
        return syntaxBraceGroup(source, parseSyntaxFragment(source));
    }

    private static SyntaxNode syntaxBraceGroup(string source, SyntaxNode[] children) {
        if (!children.length || !completeSyntax(children)) return null;
        auto fields = [SyntaxField("left", SyntaxNode.token("Lit_LBrace", "{"))];
        auto doc = rawBlockDocumentation(source);
        if (doc.present) fields ~= SyntaxField("doc_token", SyntaxNode.token("Ignored_Comment", doc.text));
        fields ~= SyntaxField("children", SyntaxNode.array(children));
        fields ~= SyntaxField("right", SyntaxNode.token("Lit_RBrace", "}"));
        return SyntaxNode.record("BraceGroup", fields);
    }

    private size_t singleRewriteSentenceEnd(string condition) {
        auto parser = new ProgramParser(condition, true, returnMode_, false, parserOptions_,
            null, false, multiline_, &spliceSyntax_);
        parser.skipEndStatements();
        if (parser.current_.kind == TokenKind.eof) return size_t.max;
        parser.parseStatement();
        if (parser.current_.kind != TokenKind.semicolon) return size_t.max;
        auto semicolon = parser.current_.offset;
        parser.advance();
        while (parser.current_.kind == TokenKind.newline) parser.advance();
        return parser.current_.kind == TokenKind.eof ? semicolon : size_t.max;
    }

    private void rewriteDoGroup(size_t start) {
        sourceRewrite_.replace(source_, start, start + 2, "{");
        sourceRewrite_.replace(source_, lastCompoundEnd_ - 4, lastCompoundEnd_, "}");
    }

    private SyntaxNode parseSyntaxLoopBody(bool legacy, string source, size_t braceStart) {
        if (!legacy) return parseSyntaxBraceGroup(source_[braceStart + 1 .. lastBlockEnd_ - 1]);
        auto children = parseSyntaxFragment(source);
        if (!completeSyntax(children)) return null;
        return SyntaxNode.record("command.DoGroup", [
            SyntaxField("left", SyntaxNode.token("KW_Do", "do")),
            SyntaxField("children", SyntaxNode.array(children)),
            SyntaxField("right", SyntaxNode.token("KW_Done", "done")),
        ]);
    }

    private void captureWhileSyntax(Token keyword, WhileCommand command) {
        SyntaxNode condition;
        if (command.expressionCondition) {
            auto expression = syntaxExpression(command.conditionSource);
            if (expression !is null)
                condition = SyntaxNode.record("condition.YshExpr", [SyntaxField("e", expression)]);
        } else {
            auto children = parseSyntaxFragment(command.conditionSource);
            if (completeSyntax(children)) condition = SyntaxNode.group("List_of_command", children);
        }
        auto body = parseSyntaxLoopBody(command.legacySyntax, command.bodySource, command.braceStart);
        if (condition !is null && body !is null) syntaxCommands_ ~= SyntaxNode.record("command.WhileUntil", [
            SyntaxField("keyword", SyntaxNode.token(command.negated ? "KW_Until" : "KW_While", keyword.text)),
            SyntaxField("cond", condition),
            SyntaxField("body", body),
        ]);
    }

    private ForCommand parseForCommand() {
        ForCommand command;
        recordKeyword();
        advance(); // for
        if (current_.kind == TokenKind.leftParen && current_.offset + 1 < source_.length &&
                source_[current_.offset + 1] == '(') {
            if (parserOptions_ !is null && parserOptions_.get("no_parse_dparen")) {
                auto error = new ParseError("Bash for loops aren't allowed (no_parse_dparen)");
                error.locate(source_, current_.offset, 2);
                throw error;
            }
            auto start = current_.offset;
            auto end = shellArithmeticEnd(source_, start);
            auto parts = parseShellArithmeticFor(source_[start + 2 .. end - 2], parserOptions_);
            if (sourceTokenTape_ !is null) sourceTokenTape_.arithmeticCommand(source_[start .. end], true);
            command.arithmeticInit = parts[0];
            command.arithmeticCondition = parts[1];
            command.arithmeticStep = parts[2];
            moveTo(end);
            skipEndStatements();
            if (current_.kind == TokenKind.leftBrace) {
                command.braceStart = current_.offset;
                command.bodySource = collectBlock();
                lastCompoundEnd_ = lastBlockEnd_;
            } else {
                if (!atRawWord("do")) throw new ParseError("Expected do or { after arithmetic for header");
                command.braceStart = current_.offset;
                recordKeyword();
                consumeRawWord("do");
                command.legacySyntax = true;
                command.bodySource = collectDoBody();
            }
            return command;
        }
        while (true) {
            // Shell keywords can be ordinary names in this position. The
            // spelling must still be an unquoted variable name.
            if (!isShellVariableName(current_.text) || current_.offset + current_.text.length != lexer_.offset) {
                throw new ParseError(format("expected loop variable at byte %s", current_.offset));
            }
            command.names ~= current_.text;
            recordKeyword();
            const nameEnd = lexer_.offset;
            advance();
            if (current_.kind != TokenKind.comma) {
                break;
            }
            if (sourceTokenTape_ !is null) {
                // In shell mode the comma terminates the preceding word.
                auto at = current_.offset;
                const joined = at == nameEnd && at + 1 < source_.length && isCommandWhitespace(source_[at + 1]);
                sourceTokenTape_.token(source_[at .. at + 1], joined ? "Lit_Comma" : null);
            }
            advance();
        }
        if (command.names.length > 3) {
            throw new ParseError("for loops support at most three loop variables");
        }
        // A newline can precede "in". An explicit semicolon ends the header.
        while (current_.kind == TokenKind.newline) advance();
        if (current_.kind == TokenKind.inKeyword) {
            recordKeyword();
            advance();
        } else {
            command.implicitArguments = true;
            if (!isEndStatement(current_.kind) && !atRawWord("do")) throw new ParseError("Expected in or do after loop variable");
        }
        if (current_.kind != TokenKind.leftParen) {
            if (command.names.length > 2) {
                throw new ParseError("Shell-word for loops accept at most two variables");
            }
            bool previousSyntax = syntaxOnly_;
            syntaxOnly_ = true;
            scope (exit) syntaxOnly_ = previousSyntax;
            while (!command.implicitArguments && current_.kind != TokenKind.leftBrace && !isEndStatement(current_.kind)) {
                auto begin = current_.offset;
                BraceWordPart[] parts;
                size_t end;
                readCommandWord(null, false, WordUse.argument, true, sourceTokenTape_ !is null ? &end : null,
                    retainSyntaxTree_ || sourceTokenTape_ !is null ? &parts : null);
                if (sourceTokenTape_ !is null) sourceTokenTape_.word(source_[begin .. end], parts);
                if (retainSyntaxTree_) command.syntaxWords ~= syntaxWord(parts, &syntaxCapture);
                command.wordSources ~= strip(source_[begin .. current_.offset]);
            }
            auto firstWordSource = command.wordSources.length ? command.wordSources[0] : "";
            bool bareIdentifier = firstWordSource.length && asciiIdentifierStart(firstWordSource[0]);
            foreach (ch; firstWordSource) if (!asciiIdentifierContinue(ch)) bareIdentifier = false;
            if (command.wordSources.length == 1 && bareIdentifier && parserOptions_ !is null && parserOptions_.get("no_parse_bare_word"))
                throw new ParseError("Surround this loop word with parens or quotes (no_parse_bare_word)");
        } else {
            if (sourceTokenTape_ !is null && source_[current_.offset .. $].startsWith("(("))
                throw new ParseError("Invalid word in for loop");
            command.expressionIterable = true;
            command.iterableSource = collectParenthesizedExpression(true, null, true);
            if (!command.iterableSource[1 .. $ - 1].strip().length)
                throw new ParseError("for iterable requires an expression");
        }
        if (current_.kind == TokenKind.leftBrace) {
            if (sourceTokenTape_ !is null && parserOptions_ !is null && !parserOptions_.get("parse_brace"))
                throw new ParseError("Expected do after for header");
            command.braceStart = current_.offset;
            command.bodySource = collectBlock();
            lastCompoundEnd_ = lastBlockEnd_;
        } else {
            if (command.expressionIterable) throw new ParseError("Expression for requires a brace body");
            if ((retainSyntaxTree_ || sourceRewrite_ !is null) &&
                    !command.implicitArguments && current_.kind == TokenKind.semicolon)
                command.syntaxSemicolon = current_;
            skipEndStatements();
            if (!atRawWord("do")) throw new ParseError("Expected do after for header");
            command.braceStart = current_.offset;
            recordKeyword();
            consumeRawWord("do");
            command.legacySyntax = true;
            command.bodySource = collectDoBody();
        }
        return command;
    }

    private void parseFor(Memory mem) {
        const start = current_.offset;
        auto command = parseForCommand();
        auto names = command.names;
        auto bodySource = command.bodySource;
        if (sourceRewrite_ !is null && command.arithmeticInit !is null) {
            // The reference leaves both the arithmetic header and body alone.
            parseNestedProgram(bodySource, attributeScope_, returnMode_, false);
        } else if (sourceRewrite_ !is null) {
            if (command.implicitArguments) {
                if (!command.legacySyntax || names.length != 1)
                    sourceRewrite_.unsupported(source_, start, "a non-shell implicit for loop");
                sourceRewrite_.implicitLoop(source_, start, command.braceStart + 2, names[0]);
                sourceRewrite_.replace(source_, lastCompoundEnd_ - 4, lastCompoundEnd_, "}");
            } else if (command.legacySyntax) {
                if (command.syntaxSemicolon.kind == TokenKind.semicolon) {
                    auto semi = command.syntaxSemicolon.offset;
                    sourceRewrite_.replace(source_, semi, semi + 1, "");
                }
                rewriteDoGroup(command.braceStart);
            } else {
                if (parserOptions_ !is null && !parserOptions_.get("parse_brace"))
                    sourceRewrite_.unsupported(source_, start, "a brace-style for loop in OSH mode");
                if (command.expressionIterable) validateExpression(command.iterableSource);
                sourceRewrite_.replace(source_, command.braceStart, command.braceStart + 1, "do {");
            }
            parseProgram(bodySource);
        } else if (retainSyntaxTree_) captureForSyntax(command);
        else {
            parseProgram(bodySource);
            if (command.expressionIterable) validateExpression(command.iterableSource);
        }
        if (syntaxOnly_) return;
        if (command.arithmeticInit !is null) {
            auto header = mem.currentCommandLocation;
            const headerLine = mem.currentLine;
            command.arithmeticInit.evaluate(mem);
            int bodyStatus;
            mem.enterLoop();
            scope (exit) mem.leaveLoop();
            while (command.arithmeticCondition.evaluate(mem) != 0) {
                try { executeProgram(bodySource, mem); }
                catch (LoopControl control) {
                    if (control.levels > 1) { --control.levels; throw control; }
                    if (control.shouldBreak) { bodyStatus = 0; break; }
                }
                bodyStatus = mem.lastStatus;
                // Executing the body moves LINENO. Both the step and the
                // next condition belong to the for header, even on continue.
                mem.currentCommandLocation = header;
                mem.currentLine = headerLine;
                command.arithmeticStep.evaluate(mem);
            }
            mem.lastStatus = bodyStatus;
            return;
        }
        int bodyStatus;
        if (!command.expressionIterable) {
            string[] words;
            if (command.implicitArguments) words = mem.shellArguments.dup;
            else foreach (source; command.wordSources) {
                auto parser = new ProgramParser(source, false, returnMode_, true, parserOptions_, null, false, false, &spliceSyntax_);
                try { words ~= parser.readCommandWord(mem); }
                catch (WordExpansionFailure error) {
                    // The header and body have already been consumed. Skip
                    // all iterations and let the loop own the failed status.
                    mem.diagnostic(error.msg);
                    mem.lastStatus = error.status;
                    checkErrexit(mem);
                    return;
                }
                if (parser.current_.kind != TokenKind.eof) throw new ParseError("Unexpected for word input");
            }
            mem.enterLoop();
            scope (exit) mem.leaveLoop();
            foreach (index, word; words) {
                Value[] bindings = names.length == 1
                    ? [Value.str(word)]
                    : [Value.integer(cast(long) index), Value.str(word)];
                if (!executeForIteration(command, bindings, mem, bodyStatus)) break;
            }
            mem.lastStatus = bodyStatus;
            return;
        }

        auto iterable = evaluate(command.iterableSource, mem);
        mem.lastStatus = 0;

        mem.enterLoop();
        scope (exit) mem.leaveLoop();
        switch (iterable.kind) {
        case ValueKind.stdinValue:
            mem.requireImpure("Stream reads");
            if (names.length > 2) throw new UsageError("Stdin iteration expects at most 2 loop variables");
            // Each iteration owns a stream snapshot, not the singleton value.
            // Body redirects may temporarily change Memory.inputFile.
            auto input = mem.inputFile;
            long lineIndex;
            while (true) {
                string text;
                import std.exception : ErrnoException;
                import core.stdc.errno : EINTR;
                try { text = input.readln(); }
                catch (ErrnoException error) {
                    if (error.errno == EINTR) continue;
                    throw new FatalRuntimeError("Error reading stdin: " ~ error.msg);
                }
                if (!text.length) break;
                if (text[$ - 1] == '\n') text = text[0 .. $ - 1];
                auto bindings = names.length == 1 ? [Value.str(text)] : [Value.integer(lineIndex), Value.str(text)];
                if (!executeForIteration(command, bindings, mem, bodyStatus)) break;
                ++lineIndex;
            }
            break;
        case ValueKind.list:
            // YSH List iteration observes its changing length as the loop
            // runs, so appends extend the loop and removals shorten it.
            size_t index;
            while (index < iterable.listValue.length) {
                auto item = iterable.listValue.items[index];
                Value[] bindings;
                if (names.length == 1) {
                    bindings = [item];
                } else if (names.length == 2) {
                    bindings = [Value.integer(cast(long) index), item];
                } else {
                    throw new YshError("List for loop accepts one or two variables");
                }
                if (!executeForIteration(command, bindings, mem, bodyStatus)) break;
                ++index;
            }
            break;
        case ValueKind.dict:
            // Dict iteration is over a stable key/value snapshot: mutations
            // during the body do not change which entries this loop visits.
            auto keys = iterable.dictValue.keys();
            auto values = iterable.dictValue.values();
            foreach (index, key; keys) {
                Value[] bindings;
                if (names.length == 1) {
                    bindings = [Value.str(key)];
                } else if (names.length == 2) {
                    bindings = [Value.str(key), values[index]];
                } else {
                    bindings = [Value.integer(cast(long) index), Value.str(key), values[index]];
                }
                if (!executeForIteration(command, bindings, mem, bodyStatus)) break;
            }
            break;
        case ValueKind.rangeValue:
            if (names.length > 2)
                throw new UsageError("Range iteration expects at most 2 loop variables");
            for (auto item = iterable.rangeLower; item < iterable.rangeUpper; ++item) {
                auto value = Value.integer(item);
                auto bindings = names.length == 1 ? [value] :
                    [Value.integer(BigInt(item) - BigInt(iterable.rangeLower)), value];
                if (!executeForIteration(command, bindings, mem, bodyStatus)) break;
            }
            break;
        default:
            throw new YshError(format("Object of type %s is not iterable", iterable.kind));
        }
        mem.lastStatus = bodyStatus;
    }

    private void captureForSyntax(ForCommand command) {
        auto body = parseSyntaxLoopBody(command.legacySyntax, command.bodySource, command.braceStart);
        if (command.arithmeticInit !is null) {
            if (body is null) return;
            auto init = command.arithmeticInit.syntaxNode(&syntaxCapture);
            auto cond = command.arithmeticCondition.syntaxNode(&syntaxCapture);
            auto update = command.arithmeticStep.syntaxNode(&syntaxCapture);
            if (init !is null && cond !is null && update !is null)
                syntaxCommands_ ~= SyntaxNode.record("command.ForExpr", [
                    SyntaxField("keyword", SyntaxNode.token("KW_For", "for")),
                    SyntaxField("init", init), SyntaxField("cond", cond), SyntaxField("update", update),
                    SyntaxField("body", body),
                ]);
            return;
        }
        SyntaxNode iterable;
        if (command.expressionIterable) {
            auto expression = syntaxExpression(command.iterableSource);
            if (expression !is null) iterable = SyntaxNode.record("for_iter.YshExpr", [
                SyntaxField("e", expression), SyntaxField("blame", SyntaxNode.token("KW_In", "in")),
            ]);
        } else if (command.implicitArguments) iterable = SyntaxNode.group("for_iter.Args", []);
        else if (completeSyntax(command.syntaxWords)) iterable = SyntaxNode.record("for_iter.Words", [
            SyntaxField("words", SyntaxNode.array(command.syntaxWords)),
        ]);
        if (body is null || iterable is null) return;
        SyntaxNode[] names;
        foreach (name; command.names) names ~= SyntaxNode.leaf(name);
        auto fields = [SyntaxField("keyword", SyntaxNode.token("KW_For", "for")),
            SyntaxField("iter_names", SyntaxNode.array(names)), SyntaxField("iterable", iterable)];
        if (command.syntaxSemicolon.kind == TokenKind.semicolon)
            fields ~= SyntaxField("semi_tok", SyntaxNode.token("Op_Semi", command.syntaxSemicolon.text));
        fields ~= SyntaxField("body", body);
        syntaxCommands_ ~= SyntaxNode.record("command.ForEach", fields);
    }

    private bool executeForIteration(ForCommand command, Value[] values, Memory mem, ref int status) {
        // Each lexical loop frame can outlive the iteration through its
        // closures. Mutations of enclosing bindings still use the same cells.
        const ownFrame = mem.options.get("for_loop_frames");
        if (ownFrame) mem.pushEnclosed(mem.currentFrame);
        scope (exit) if (ownFrame) mem.popFrame();

        foreach (index, name; command.names) {
            if (command.legacySyntax && !ownFrame) mem.setShellVar(name, values[index]);
            else mem.declareLocal(name, values[index]);
        }
        try {
            executeProgram(command.bodySource, mem);
            status = mem.lastStatus;
        } catch (LoopControl control) {
            if (control.levels > 1) { --control.levels; throw control; }
            status = 0;
            return !control.shouldBreak;
        }
        return true;
    }

    private void parseJson(Memory mem) {
        prepareJson(mem)();
    }

    private void delegate() prepareJson(Memory mem) {
        auto builtinName = current_.text;
        auto encoding = builtinName == "json8" ? WriteEncoding.j8 : WriteEncoding.json;
        bool hasTyped;
        advance(); // json
        string[] words;
        while (!isEndStatement(current_.kind) && current_.kind != TokenKind.leftParen) {
            words ~= readCommandWord(mem);
        }
        hasTyped = current_.kind == TokenKind.leftParen;
        auto arguments = hasTyped
            ? parseTypedArguments("(" ~ collectParenthesizedExpression(true) ~ ")", true)
            : parseTypedArguments("()", true);
        if (!isEndStatement(current_.kind)) throw new ParseError("Unexpected words after JSON typed arguments");
        auto values = arguments.eval(mem);
        return () {
        runParsedBuiltin(mem, builtinName, {
            if (!((words.length == 1 || (words.length == 2 && words[1] == "--")) &&
                    (words[0] == "write" || words[0] == "read")))
                throw new UsageError(builtinName ~ ": expected read or write with no word arguments");
            if (words[0] == "read") {
                import yshd.data_decode : decodeDataValue, DataDecodeError;
                import yshd.state : FramePlace;
                Value place;
                if (hasTyped) {
                    if (values.positional.length != 1 || values.named.length || values.hasBlock ||
                            values.positional[0].kind != ValueKind.placeValue)
                        throw new YshTypeError("json read expects one Place argument");
                    place = values.positional[0];
                } else place = Value.place(new FramePlace(mem.currentFrame, "_reply"));
                string contents;
                try {
                    while (true) {
                        auto chunk = mem.inputFile.readln();
                        if (!chunk.length) break;
                        contents ~= chunk;
                    }
                    auto value = decodeDataValue(contents, encoding == WriteEncoding.j8);
                    place.placeValue.assign(value);
                } catch (DataDecodeError error) {
                    mem.writeDiagnostic(builtinName ~ " read: " ~ error.msg);
                    mem.lastStatus = 1;
                    return;
                } catch (ErrnoException error) {
                    mem.writeDiagnostic(builtinName ~ " read: " ~ error.msg);
                    mem.lastStatus = 1;
                    return;
                }
                mem.lastStatus = 0;
                return;
            }
            if (values.positional.length != 1 || values.hasBlock)
                throw new YshTypeError("json write expects one typed argument");
            auto options = dataOptions(values.named, 2);
            // Buffer before writing so errors never leave an incomplete document.
            try {
                auto message = encodeDataValue(values.positional[0], encoding, options.space, options.typeErrors);
                mem.outputFile.writeln(message);
            } catch (DataEncodeError error) {
                mem.writeDiagnostic(builtinName ~ " write: " ~ error.msg);
                mem.lastStatus = 1;
                return;
            }
            mem.lastStatus = 0;
        });
        };
    }

    private void parsePrettyPrint(Memory mem) {
        preparePrettyPrint(mem)();
    }

    private void delegate() preparePrettyPrint(Memory mem) {
        advance(); // pp
        string[] words;
        while (!isEndStatement(current_.kind) && !atTypedArguments())
            words ~= readCommandWord(mem);
        SourcePosition location;
        ParsedArguments parsed;
        if (atTypedArguments()) {
            location = mem.sourcePosition(source_, current_.offset);
            parsed = parseCommandArguments();
        }
        if (!isEndStatement(current_.kind)) throw new ParseError("Unexpected words after pp typed arguments");
        auto values = parsed !is null ? parsed.eval(mem) : EvaluatedArguments.init;
        return () { runParsedBuiltin(mem, "pp", { runPrettyPrint(words, values, location, mem); }); };
    }

    private void runPrettyPrint(string[] words, EvaluatedArguments values, SourcePosition location, Memory mem) {
        if (words.length && words[0] == "--") words = words[1 .. $];
        if (!words.length) {
            if (values.positional.length != 1 ||
                    (values.named !is null && values.named.length) || values.hasBlock)
                throw new YshTypeError("pp expects one typed argument");
            import yshd.source_report : formatSourceExcerpt, formatSourcePrefix;
            mem.outputFile.writeln("\n", formatSourceExcerpt(location),
                prettyValue(values.positional[0], terminalWidth(mem.outputFile.fileno()),
                    formatSourcePrefix(location)));
            mem.lastStatus = 0;
            return;
        }
        auto action = words[0];
        if (action == "gc-stats_") {
            import core.memory : GC;
            import std.format : format;
            if (words.length != 1 || values.positional.length ||
                    (values.named !is null && values.named.length) || values.hasBlock)
                throw new UsageError("pp gc-stats_ takes no arguments");
            mem.requireImpure("Garbage collector statistics");
            // Keep runtime diagnostics off the command's data stream. Query
            // the current counters without forcing a collection to update them.
            auto heap = GC.stats();
            auto profile = GC.profileStats();
            mem.writeDiagnostic(format("gc used_bytes=%d free_bytes=%d thread_allocated_bytes=%d collections=%d",
                heap.usedSize, heap.freeSize, heap.allocatedInCurrentThread, profile.numCollections));
            mem.lastStatus = 0;
            return;
        }
        if (action == "frame_vars_") {
            string[] names;
            foreach (name, cell; mem.currentFrame.cells) names ~= name;
            mem.outputFile.writeln("    [frame_vars_] ", names.join(" "));
            mem.lastStatus = 0;
            return;
        }
        if (action == "cell_") {
            mem.lastStatus = 0;
            foreach (name; words[1 .. $]) {
                if (!name.length || !asciiIdentifierStart(name[0])) throw new UsageError("pp cell_: invalid variable name");
                foreach (ch; name) if (!asciiIdentifierContinue(ch)) throw new UsageError("pp cell_: invalid variable name");
                auto cell = mem.getCell(name);
                if (cell is null) {
                    mem.writeDiagnostic("pp: Couldn't find a variable named " ~ name);
                    mem.lastStatus = 1;
                } else mem.outputFile.writeln(prettyCell(name, cell));
            }
            return;
        }
        if (action == "proc") {
            import yshd.command_lookup : reflectedProcedure;
            import yshd.completion : completionProcedureNames;
            import yshd.io_ysh : encodeJ8String;
            import yshd.trace : canOmitJ8Quotes;
            auto names = words.length > 1 ? words[1 .. $] : completionProcedureNames(mem);
            Value[] procedures;
            foreach (name; names) {
                auto procedure = reflectedProcedure(name, mem);
                if (procedure.kind == ValueKind.nullValue && words.length > 1) {
                    import yshd.traps : shellQuote;
                    mem.writeDiagnostic("Invalid proc " ~ shellQuote(name));
                    mem.lastStatus = 1;
                    return;
                }
                procedures ~= procedure;
            }
            mem.outputFile.writeln("proc_name\tdoc_comment");
            string field(string value) { return canOmitJ8Quotes(value) ? value : encodeJ8String(value); }
            foreach (index, procedure; procedures) {
                if (procedure.kind != ValueKind.procValue) continue;
                auto proc = cast(YshProc)procedure.callableValue;
                mem.outputFile.writeln(field(names[index]), "\t", field(proc.documentation.text));
            }
            mem.lastStatus = 0;
            return;
        }
        if (action != "value" && action != "test_" && action != "asdl_") throw new UsageError("pp: invalid action " ~ action);
        if (words.length != 1) throw new UsageError("pp: unexpected word arguments");
        if (values.positional.length != 1 ||
                (values.named !is null && values.named.length) || values.hasBlock)
            throw new YshTypeError("pp expects one typed argument");
        auto value = values.positional[0];
        if (action == "value") mem.outputFile.writeln(prettyValue(value, terminalWidth(mem.outputFile.fileno())));
        else if (action == "asdl_") mem.outputFile.writeln(asdlValue(value, terminalWidth(mem.outputFile.fileno())));
        else {
            if (value.kind <= ValueKind.dict || value.kind == ValueKind.objectValue) mem.outputFile.write("(", kindName(value), ")   ");
            mem.outputFile.writeln(encodeDataValue(value, WriteEncoding.j8, -1, false, true));
        }
        mem.lastStatus = 0;
    }

    private void runRead(string[] words, EvaluatedArguments arguments, bool hasTyped, bool hasBlock, Memory mem) {
        import yshd.read_builtin : runReadBuiltin;
        runReadBuiltin(words, arguments, hasTyped, hasBlock, mem);
    }

    private void parseTry(Memory mem) {
        advance(); // try
        auto body = collectBlock();

        auto error = Value.dict();
        auto optionNumbers = mem.options.expand("errexit");
        mem.options.push(optionNumbers, true);
        scope (exit) mem.options.pop(optionNumbers);
        auto savedSuppression = mem.errexitSuppression;
        mem.errexitSuppression = 0;
        scope (exit) mem.errexitSuppression = savedSuppression;
        bool reportFlushError = true;
        scope (exit) flushBuiltinOutput(mem, "try", reportFlushError);
        scope (failure) reportFlushError = false;
        try {
            .executeProgram(body, mem, false, multiline_, null, false, &spliceSyntax_, false, hereDocumentPolicy_);
            error.dictValue.set("code", Value.integer(0));
        } catch (Errexit caught) {
            error.dictValue.set("code", Value.integer(caught.status));
        } catch (StructuredError caught) {
            error = Value.dictRef(caught.properties);
        } catch (YshError caught) {
            // Fatal runtime errors can carry the status of a child command.
            if (caught.status != 3 || cast(FatalRuntimeError)caught !is null) throw caught;
            error.dictValue.set("code", Value.integer(3));
        } catch (ErrnoException caught) {
            // This is the outer builtin I/O boundary, not a caught shell
            // error. Inner redirections have restored stderr, and Try.Run
            // never reached its assignments to the error registers.
            reportFlushError = false;
            mem.writeDiagnostic("ysh-d: try builtin I/O error: " ~ caught.msg);
            mem.lastStatus = 1;
            return;
        }
        mem.recordTry(error);
        mem.lastStatus = 0;
    }

    private void parseErrorBuiltin(Memory mem) {
        advance();
        string[] words;
        while (!isEndStatement(current_.kind) && current_.kind != TokenKind.leftParen)
            words ~= readCommandWord(mem);
        auto properties = new YshDict();
        int code = 10;
        if (current_.kind == TokenKind.leftParen) {
            auto parsed = parseTypedArguments("(" ~ collectParenthesizedExpression() ~ ")");
            // The reference checks the required word message before any typed
            // argument is evaluated, including an otherwise invalid code.
            if (words.length == 0) {
                mem.errorFile.writeln("ysh-d: error requires a message");
                mem.lastStatus = 2;
                return;
            }
            auto arguments = parsed.eval(mem);
            if (arguments.positional.length || arguments.hasBlock)
                throw new YshError("error accepts only named typed arguments");
            properties = arguments.named;
            auto codeValue = properties.find("code");
            if (codeValue !is null) {
                if (codeValue.kind != ValueKind.integer) throw new YshError("error code must be Int");
                code = to!int(codeValue.integerValue);
                properties.erase("code");
            }
        }
        if (words.length == 0 || code == 0) {
            mem.errorFile.writeln("ysh-d: error requires a message and a nonzero code");
            mem.lastStatus = 2;
            return;
        }
        throw new StructuredError(code, words[0], properties);
    }

    private void parseCall(Memory mem) {
        advance(); // call
        if (isEndStatement(current_.kind)) {
            throw new YshError("call requires a function-call expression");
        }
        evaluateTestList(collectRhs(), mem);
    }

    /// Translate builtin/io_ysh.py:Write for the already-translated word
    /// forms. JSON/J8 string encoding follows data_lang/j8.py.
    private void parseWrite(Memory mem) {
        advance(); // write
        string separator = "\n";
        string ending = "\n";
        bool noNewline;
        bool jsonEncoding;
        bool j8Encoding;
        bool options = true;
        string[] arguments;

        while (!isEndStatement(current_.kind)) {
            if (options && atRawWord("--sep")) {
                consumeRawWord("--sep");
                separator = readLiteralWord("--sep requires a separator word");
            } else if (options && atRawWord("--end")) {
                consumeRawWord("--end");
                ending = readLiteralWord("--end requires an ending word");
            } else if (options && atRawWord("--json")) {
                consumeRawWord("--json");
                jsonEncoding = true;
            } else if (options && atRawWord("--j8")) {
                consumeRawWord("--j8");
                j8Encoding = true;
            } else if (options && atRawWord("-n")) {
                consumeRawWord("-n");
                noNewline = true;
            } else if (options && atRawWord("--")) {
                consumeRawWord("--");
                options = false;
            } else if (options && current_.kind == TokenKind.minus) {
                throw new YshError(format(
                    "invalid write option beginning at byte %s", current_.offset));
            } else {
                arguments ~= readCommandWord(mem);
            }
        }

        if (noNewline) {
            ending = "";
        }

        // builtin/io_ysh.py tests json before j8 when both flags are present.
        auto encoding = jsonEncoding
            ? WriteEncoding.json
            : (j8Encoding ? WriteEncoding.j8 : WriteEncoding.plain);
        mem.outputFile.write(renderWrite(arguments, separator, ending, encoding));
        mem.lastStatus = 0;
    }

    /// Translate builtin/io_osh.py:Echo for the command-word forms currently
    /// handled by the D word evaluator. ParseLikeEcho accepts any leading
    /// combination of -e and -n; the first non-flag word ends flag parsing.
    private void parseEcho(Memory mem) {
        advance(); // echo
        bool noNewline;
        bool interpretEscapes;
        string[] arguments;
        bool parsingFlags = true;

        while (!isEndStatement(current_.kind)) {
            if (parsingFlags &&
                    consumeEchoFlags(noNewline, interpretEscapes)) {
                continue;
            }
            parsingFlags = false;
            arguments ~= readCommandWord(mem);
        }
        mem.outputFile.write(renderEcho(arguments, noNewline, interpretEscapes));
        mem.lastStatus = 0;
    }

    private bool consumeEchoFlags(ref bool noNewline,
            ref bool interpretEscapes) {
        if (current_.kind != TokenKind.minus) {
            return false;
        }

        auto start = current_.offset;
        auto end = start;
        while (end < source_.length && !isCommandWhitespace(source_[end])) {
            ++end;
        }

        auto word = source_[start .. end];
        if (word.length < 2 || word[0] != '-') {
            return false;
        }

        foreach (flag; word[1 .. $]) {
            if (flag != 'e' && flag != 'n') {
                return false;
            }
        }

        foreach (flag; word[1 .. $]) {
            if (flag == 'e') {
                interpretEscapes = true;
            } else {
                noNewline = true;
            }
        }
        consumeRawWord(word);
        return true;
    }

    private void runWrite(string[] words, YshDict named, Memory mem) {
        import yshd.write_options : writeOutput;
        mem.outputFile.write(writeOutput(words, named));
        mem.lastStatus = 0;
    }

    private void runEcho(string[] words, Memory mem) {
        bool noNewline, interpretEscapes;
        size_t index;
        const simple = mem.options.get("simple_echo");
        for (; !simple && index < words.length; ++index) {
            auto word = words[index];
            if (word.length < 2 || word[0] != '-') break;
            bool valid = true;
            foreach (flag; word[1 .. $]) if (flag != 'e' && flag != 'n') valid = false;
            if (!valid) break;
            foreach (flag; word[1 .. $]) {
                if (flag == 'n') noNewline = true;
                else interpretEscapes = true;
            }
        }
        mem.outputFile.write(renderEcho(words[index .. $], noNewline, interpretEscapes));
        mem.lastStatus = 0;
    }

    private void runType(string[] words, Memory mem) {
        bool all, pathOnly, forcePath, shortKind, skipFunctions;
        size_t index;
        for (; index < words.length; ++index) {
            auto word = words[index];
            if (word == "--") { ++index; break; }
            if (word.length < 2 || word[0] != '-') break;
            foreach (flag; word[1 .. $]) {
                switch (flag) {
                case 'a': all = true; break;
                case 'p': pathOnly = true; break;
                case 'P': forcePath = true; break;
                case 't': shortKind = true; break;
                case 'f': skipFunctions = true; break;
                default: throw new UsageError("type: invalid flag " ~ word);
                }
            }
        }
        mem.lastStatus = 0;
        foreach (name; words[index .. $]) {
            if (forcePath) {
                auto paths = mem.searchPath.lookupReflect(name, all);
                foreach (path; paths) mem.outputFile.writeln(path);
                if (!paths.length) mem.lastStatus = 1;
                continue;
            }
            auto resolutions = resolveCommand(name, mem, all, !skipFunctions);
            if (!resolutions.length) {
                if (!shortKind) mem.errorFile.writeln(name, ": not found");
                mem.lastStatus = 1;
                continue;
            }
            foreach (resolution; all ? resolutions : resolutions[0 .. 1]) {
                if (shortKind) mem.outputFile.writeln(resolution.kind);
                else if (pathOnly) { if (resolution.kind == "file") mem.outputFile.writeln(resolution.detail); }
                else {
                    printResolution(resolution, mem);
                    if (resolution.kind == "function") {
                        auto functionValue = mem.builtins.shellFunctions.get(name);
                        mem.outputFile.writeln((cast(YshProc)functionValue.callableValue).renderShellFunction());
                    }
                }
            }
        }
    }

    private void runInvokeShow(string[] names, Memory mem) {
        import yshd.command_lookup : CommandResolution;
        import yshd.pretty : encodeYshString;
        string tableWord(string word) {
            bool bare = word.length != 0;
            foreach (ch; word) if (!asciiIdentifierContinue(ch) && "-./".indexOf(ch) < 0) bare = false;
            return bare ? word : encodeYshString(word);
        }
        mem.outputFile.write(format("%-8s%-12s%-12s%s\n", "#.qtt8", "name", "kind", "detail"));
        foreach (name; names) {
            auto resolutions = resolveCommand(name, mem, true, true, true);
            if (!resolutions.length) resolutions ~= CommandResolution(name, "-", "-");
            foreach (resolution; resolutions) {
                auto kind = resolution.kind == "function" ? "sh-func" : resolution.kind == "file" ? "extern" : resolution.kind;
                mem.outputFile.write(format("%-8s%-12s%-12s%s\n", "", tableWord(name), kind,
                    resolution.detail.length ? tableWord(resolution.detail) : "-"));
            }
        }
        mem.lastStatus = 0;
    }

    // The lexer reserves adjacent braces for compact definitions. As an
    // ordinary argument (e.g. xargs -I {}) they are a single literal word.
    private bool compactBraceArgument() {
        return current_.kind == TokenKind.leftBrace && source_[current_.offset .. $].startsWith("{}");
    }

    private string[] readCommandWord(Memory mem, bool assignmentPosition = false, WordUse use = WordUse.argument,
            bool braceExpansion = true, size_t* sourceEnd = null, BraceWordPart[]* sourceParts = null) {
        lastWordTriple_ = false;
        lastWordStatic_ = true;
        if (current_.kind == TokenKind.rightBrace && use != WordUse.command &&
                parserOptions_ !is null && !parserOptions_.get("parse_brace")) {
            auto start = current_.offset;
            if (sourceParts !is null) *sourceParts ~= BraceWordPart(current_, source_[start .. start + 1]);
            if (sourceEnd !is null) *sourceEnd = start + 1;
            advance();
            return ["}"];
        }
        if (compactBraceArgument()) {
            const start = current_.offset;
            auto spelling = source_[start .. start + 2];
            advance();
            require(TokenKind.rightBrace, "}");
            if (sourceParts !is null) *sourceParts ~= BraceWordPart(Token(TokenKind.name, spelling, start), spelling);
            if (sourceEnd !is null) *sourceEnd = start + 2;
            return [spelling];
        }
        if (current_.kind == TokenKind.at) {
            auto after = current_.offset + 1;
            char next = after < source_.length ? source_[after] : '\0';
            bool spliceToken = asciiIdentifierStart(next) || next == '[' || next == '(';
            bool spliceEnabled = spliceSyntax_.enabled;
            bool builtinSplice = source_[after .. $].startsWith("{.");
            if (spliceToken && spliceEnabled) {
                lastWordStatic_ = false;
                if (sourceParts is null) return parseArraySplice(mem, sourceEnd);
                auto token = current_;
                size_t end;
                auto result = parseArraySplice(mem, &end);
                *sourceParts ~= BraceWordPart(token, source_[token.offset .. end]);
                if (sourceEnd !is null) *sourceEnd = end;
                return result;
            }
            if (builtinSplice && spliceEnabled)
                throw new ParseError("Builtin word splice @{. ...} is not translated");
            if (!spliceToken && !builtinSplice && spliceSyntax_.reserveLiteral)
                throw new ParseError("Literal @ starting a word must be quoted (parse_at_all)");
        }
        size_t assignmentEquals = size_t.max;
        bool assignmentBuiltin = use == WordUse.assignmentBuiltin;
        if ((assignmentPosition || assignmentBuiltin) && current_.kind == TokenKind.name) {
            auto end = current_.offset;
            while (end < source_.length && asciiIdentifierContinue(source_[end])) ++end;
            if (assignmentBuiltin && source_[end .. $].startsWith("+=")) ++end;
            if (end < source_.length && source_[end] == '=') assignmentEquals = end;
        }
        auto assignment = assignmentEquals != size_t.max;
        auto captures = AssignmentCaptureScope(!syntaxOnly_ && assignmentBuiltin && assignment ? mem : null);
        string[] expanded;
        if (!syntaxOnly_ && (!assignment || assignmentBuiltin) && braceExpansion &&
                readBraceWord(mem, expanded, use, assignmentEquals))
            return expanded;
        BraceWordPart[] braceParts;
        const checkBraces = syntaxOnly_ && (!assignment || assignmentBuiltin) && braceExpansion &&
            wordMayContainBrace(current_.offset);
        if (checkBraces && sourceParts is null) sourceParts = &braceParts;
        auto word = readScalarWord(mem, false, false, assignmentPosition || assignmentBuiltin,
            sourceParts, !assignment || assignmentBuiltin, sourceEnd,
            assignment ? TildeMode.assignment : TildeMode.leading, assignmentEquals);
        if (checkBraces) {
            auto braces = detectBraceWord(*sourceParts, source_);
            if (edits_ !is null && braces.present) lastWordStatic_ = false;
        }
        if (edits_ !is null && (word.hasGlob(true) || word.hasExtendedGlob)) lastWordStatic_ = false;
        if (syntaxOnly_) return [word.text(true)];
        return commandWordArguments(word, mem, use, assignment);
    }

    private static string[] commandWordArguments(ShellWord word, Memory mem, WordUse use, bool assignment) {
        if (assignment) {
            if (use == WordUse.assignmentBuiltin && word.hasArray && mem.options.get("strict_array"))
                throw new FatalRuntimeError("This word should yield a string, but it contains an array");
            return [word.text()];
        }
        if (use == WordUse.assignmentBuiltin) return word.assignmentBuiltinArguments();
        import yshd.pattern : expandShellWord;
        return expandShellWord(word, mem, use == WordUse.command);
    }

    private BraceWord readBraceWordSyntax(out size_t end) {
        auto start = current_.offset;
        if (!wordMayContainBrace(start)) return BraceWord.init;
        auto parser = new ProgramParser(source_[start .. $], true, returnMode_, true,
            parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_, true, ParameterWordMode.none, false,
            null, hereDocumentPolicy_);
        BraceWordPart[] parts;
        parser.readScalarWord(null, false, false, false, &parts, true);
        end = start + parser.current_.offset;
        return detectBraceWord(parts, source_[start .. $]);
    }

    private bool wordMayContainBrace(size_t start) const {
        // An isolated argument brace in OSH mode has no alternatives.
        // A fresh scanner at this offset would see a command group.
        if (current_.kind == TokenKind.name && current_.text == "{" &&
                completeCommandWord(source_, current_)) return false;
        // An ordinary literal word stops at its first shell delimiter. Do
        // not restart the lexer on every argument when a later word has `{`.
        foreach (index, char ch; source_[start .. $]) {
            if (ch == '{') return true;
            if ("\"'$\\`".indexOf(ch) >= 0) return source_[start + index .. $].indexOf('{') >= 0;
            if ("@,?*+!".indexOf(ch) >= 0 && start + index + 1 < source_.length &&
                    source_[start + index + 1] == '(')
                return source_[start + index + 2 .. $].indexOf('{') >= 0;
            if (" \t\r\n;|&()<>".indexOf(ch) >= 0) return false;
        }
        return false;
    }

    private bool readBraceWord(Memory mem, out string[] result, WordUse use, size_t assignmentEquals) {
        auto assignment = assignmentEquals != size_t.max;
        if (assignment) assignmentEquals -= current_.offset;
        size_t end;
        auto brace = readBraceWordSyntax(end);
        if (!brace.present) return false;
        while (current_.offset < end) advance();
        foreach (alternative; brace.expand()) {
            if (!alternative.length) continue;
            ShellWord word;
            bool tildeAllowed = !assignment;
            bool afterBareTilde;
            for (size_t index; index < alternative.length;) {
                auto part = alternative[index];
                if (tildeAllowed && part.token.kind == TokenKind.tilde) {
                    auto next = appendBraceTilde(alternative, index, word, mem, assignment);
                    if (next != index) {
                        afterBareTilde = next == index + 1;
                        index = next;
                        tildeAllowed = false;
                        continue;
                    }
                }
                ++index;
                tildeAllowed = assignment && assignmentTildeFollows(part.token, assignmentEquals, afterBareTilde);
                afterBareTilde = false;
                switch (part.token.kind) {
                case TokenKind.backtickSubstitution:
                    word.append(backtickOutput(part.token.text, mem), false, true);
                    break;
                case TokenKind.processSubIn: case TokenKind.processSubOut:
                    appendProcessSubstitution(part.token, mem, word);
                    lastWordStatic_ = false;
                    break;
                case TokenKind.dollar:
                    auto substitution = new ProgramParser(part.source, false, returnMode_, true,
                        parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
                    size_t substitutionEnd;
                    substitution.appendScalarSubstitution(mem, substitutionEnd, word);
                    lastWordStatic_ = false;
                    break;
                case TokenKind.doubleQuoted:
                    evaluateDoubleQuoted(part.token.text, mem, QuoteContext.doubleQuoted, &word);
                    break;
                case TokenKind.extendedGlobOpen:
                    auto group = new ProgramParser(part.source, false, returnMode_, true,
                        parserOptions_, null, attributeScope_, multiline_, &spliceSyntax_);
                    if (group.current_.kind == TokenKind.at)
                        group.current_ = group.lexer_.openLeadingAtExtendedGlob();
                    group.readExtendedGlob(word, mem);
                    lastWordStatic_ = false;
                    break;
                case TokenKind.charValue: case TokenKind.stringValue:
                    word.append(part.token.text, true);
                    break;
                default:
                    word.appendLiteral(part.source);
                    break;
                }
            }
            result ~= commandWordArguments(word, mem, use, assignment);
        }
        return true;
    }

    private static bool tildeDelimiter(char ch, bool assignment) {
        return ch == '/' || (assignment && ch == ':');
    }

    private static bool assignmentTildeFollows(Token part, size_t equals, bool afterBareTilde) {
        // TildeDetectAssign keeps looking after the first slash consumed by
        // a bare ~, then resumes its usual rule for subsequent word parts.
        return part.kind == TokenKind.colon || part.offset == equals ||
            (afterBareTilde && part.kind == TokenKind.slash);
    }

    private static size_t appendBraceTilde(BraceWordPart[] parts, size_t index,
            ref ShellWord word, Memory mem, bool assignment) {
        auto first = index + 1;
        auto end = first;
        string user;
        while (end < parts.length && !tildeDelimiter(parts[end].source[0], assignment)) {
            if (parts[end].fromRange) return index;
            // Multiple D tokens may represent one literal username. A gap
            // between pieces from different brace arms ends that literal.
            if (end > first && parts[end - 1].token.offset + parts[end - 1].source.length !=
                    parts[end].token.offset) return index;
            foreach (char ch; parts[end].source) if (!tildeUserByte(ch)) return index;
            user ~= parts[end++].source;
        }
        word.append(evaluateTilde(user, mem), true);
        return end;
    }

    private size_t appendTilde(ref ShellWord word, Memory mem, bool assignment, out bool bare) {
        if (lexer_.inExtendedGlobArm || source_[current_.offset] != '~') return 0;
        auto first = current_.offset + 1;
        while (source_[first .. $].startsWith("\\\n")) first += 2;
        auto end = first;
        while (end < source_.length && tildeUserByte(source_[end])) ++end;
        auto after = end;
        while (source_[after .. $].startsWith("\\\n")) after += 2;
        if (after < source_.length && !tildeDelimiter(source_[after], assignment) &&
                (lexer_.atParameterWordTopLevel || " \t\r\n;|&()<>".indexOf(source_[after]) < 0)) return 0;
        if (lexer_.offset > end) return 0;
        word.append(evaluateTilde(source_[first .. end], mem), true);
        bare = first == end;
        lexer_.skipScalarExpansion(end);
        advance();
        return end;
    }

    private size_t readExtendedGlob(ref ShellWord word, Memory mem, SyntaxNode* syntax = null) {
        if (!extendedGlobSupported)
            throw new ParseError("Extended glob requires libc FNM_EXTMATCH support");
        const opener = current_;
        const operation = opener.text[0];
        advance();
        ShellWord[] arms;
        SyntaxNode[] syntaxArms;
        while (true) {
            ShellWord arm;
            BraceWordPart[] armParts;
            if (current_.kind != TokenKind.extendedGlobPipe && current_.kind != TokenKind.extendedGlobClose) {
                if (spliceSyntax_.enabled && current_.kind == TokenKind.at && lexer_.canOpenLeadingAtExtendedGlob) {
                    auto start = current_;
                    size_t end;
                    arm.appendArray(parseArraySplice(mem, syntax !is null ? &end : null));
                    if (syntax !is null) armParts ~= BraceWordPart(start, source_[start.offset .. end]);
                } else arm = readScalarWord(mem, false, false, false, syntax !is null ? &armParts : null, true);
            }
            if (syntax !is null)
                syntaxArms ~= armParts.length ?
                    syntaxWord(armParts, &syntaxCapture, SyntaxTilde.literal, SyntaxWordMode.extendedGlob) :
                    SyntaxNode.group("w", []);
            arms ~= arm;
            if (current_.kind == TokenKind.extendedGlobClose) break;
            if (current_.kind != TokenKind.extendedGlobPipe)
                throw new ParseError("Expected | or ) in extended glob");
            advance();
        }
        auto end = lexer_.offset;
        if (syntax !is null && completeSyntax(syntaxArms)) {
            import yshd.syntax_tree : extendedGlobId;
            *syntax = SyntaxNode.record("word_part.ExtGlob", [
                SyntaxField("op", SyntaxNode.token(extendedGlobId(operation), opener.text)),
                SyntaxField("arms", SyntaxNode.array(syntaxArms)),
                SyntaxField("right", SyntaxNode.token("Right_ExtGlob", current_.text)),
            ]);
        }
        advance();
        word.appendExtendedGlob(operation, arms);
        lastWordStatic_ = false;
        return end;
    }

    private static bool acceptsQuotedAssignmentPrefix(string prefix) {
        while (prefix.endsWith("\\\n")) prefix = prefix[0 .. $ - 2];
        if (!prefix.endsWith("=")) return false;
        prefix = prefix[0 .. $ - 1];
        if (prefix.endsWith("+")) {
            prefix = prefix[0 .. $ - 1];
            if (!prefix.length || !asciiIdentifierStart(prefix[0])) return false;
            foreach (ch; prefix) if (!asciiIdentifierContinue(ch)) return false;
            return true;
        }
        while (prefix.endsWith("\\\n")) prefix = prefix[0 .. $ - 2];
        if (!prefix.length) return false;
        bool decimal = true;
        foreach (char ch; prefix) {
            if (!asciiIdentifierContinue(ch) && ch != '.' && ch != '-' && cast(ubyte)ch < 128)
                return false;
            decimal = decimal && ch >= '0' && ch <= '9';
        }
        // One- and two-digit command words are Lit_Number, not Lit_Chars.
        return !decimal || prefix.length > 2;
    }

    private ShellWord readScalarWord(Memory mem, bool pattern = false, bool regex = false,
            bool literalBraces = false, BraceWordPart[]* sourceParts = null,
            bool preserveArrays = false, size_t* sourceEnd = null, TildeMode tildeMode = TildeMode.leading,
            size_t assignmentEquals = size_t.max) {
        if (spliceSyntax_.enabled && lexer_.atParameterWordTopLevel && current_.kind == TokenKind.at &&
                lexer_.canOpenLeadingAtExtendedGlob) throw new ParseError("Unexpected token after @()");
        auto end = current_.offset;
        const wordStart = end;
        ShellWord result;
        bool consumed;
        size_t parts;
        bool tripleQuoted;
        bool hasBrace, allowQuotedJoin, prefixedSingleQuote;
        size_t quoteOffset = size_t.max;
        size_t quoteCount;
        Token lastPart;
        bool tildeAllowed = tildeMode != TildeMode.literal && assignmentEquals == size_t.max;
        bool afterBareTilde;
        const assignmentTildes = tildeMode == TildeMode.assignment;
        ptrdiff_t braceBalance;
        size_t regexDepth;
        while (true) {
            // The lexer removes a backslash-newline, including in a word.
            while (end + 1 < source_.length && source_[end .. end + 2] == "\\\n") end += 2;
            if (regexDepth && current_.offset > end) {
                auto gap = source_[end .. current_.offset];
                foreach (ch; gap) if (" \t\r".indexOf(ch) < 0)
                    throw new ParseError("Unexpected skipped text inside regular expression group");
                result.append(gap, false);
                if (sourceParts !is null) *sourceParts ~= BraceWordPart(Token(TokenKind.name, gap, end), gap);
                end = current_.offset;
            }
            // A closing paren after the regex belongs to the surrounding test.
            // At the start of the operand it can be the legacy literal regex.
            if (regex && consumed && !regexDepth && current_.kind == TokenKind.rightParen) break;
            if (regex && !regexDepth && current_.offset == end && end < source_.length &&
                    "&<>".indexOf(source_[end]) >= 0 && !isProcessSubstitution(current_.kind)) {
                auto error = new ParseError("Unexpected operator in regular expression");
                error.locate(source_, end);
                throw error;
            }
            bool patternToken = pattern && (current_.kind == TokenKind.star ||
                current_.kind == TokenKind.starStar || current_.kind == TokenKind.leftBracket ||
                current_.kind == TokenKind.rightBracket || current_.kind == TokenKind.caret ||
                current_.kind == TokenKind.bang || current_.kind == TokenKind.percent ||
                current_.kind == TokenKind.tilde);
            bool attachedBrace = literalBraces && (consumed || pattern) &&
                (current_.kind == TokenKind.leftBrace || current_.kind == TokenKind.rightBrace);
            if (current_.offset != end || !(isCommandWordToken(current_.kind) || patternToken ||
                    attachedBrace || current_.kind == TokenKind.at ||
                    (regex && current_.kind != TokenKind.eof && (regexDepth || !isEndStatement(current_.kind))))) break;
            auto part = current_;
            lastPart = part;
            if (!parts) {
                allowQuotedJoin = part.kind == TokenKind.tilde ||
                    (part.kind == TokenKind.stringValue && part.text.length == 0 && source_[part.offset] == '\'');
                prefixedSingleQuote = part.kind == TokenKind.stringValue && !pattern &&
                    !lexer_.atParameterWordTopLevel && "rub".indexOf(source_[part.offset]) >= 0;
            } else if (prefixedSingleQuote) {
                auto error = new ParseError("Unexpected token after YSH single-quoted string");
                error.locate(source_, part.offset, debugWordLength(source_, part));
                throw error;
            }
            if (part.kind == TokenKind.name && (part.text == "{" || part.text == "}")) {
                hasBrace = true;
                braceBalance += part.text == "{" ? 1 : -1;
            }
            if (part.kind == TokenKind.stringValue || part.kind == TokenKind.doubleQuoted ||
                    (part.kind == TokenKind.dollar && source_[part.offset .. $].startsWith("$\""))) {
                quoteOffset = part.offset;
                ++quoteCount;
            }
            ++parts;
            if ((current_.kind == TokenKind.stringValue || current_.kind == TokenKind.doubleQuoted) &&
                    lexer_.offset - current_.offset >= 6) {
                auto raw = source_[current_.offset .. lexer_.offset];
                if (raw[0 .. 3] == "'''" || raw[0 .. 3] == "\"\"\"" ||
                        (raw.length >= 7 && raw[1 .. 4] == "'''")) tripleQuoted = true;
            }
            bool bareTilde;
            size_t tildeEnd = !syntaxOnly_ && tildeAllowed ? appendTilde(result, mem, assignmentTildes, bareTilde) : 0;
            tildeAllowed = assignmentTildes && assignmentTildeFollows(part, assignmentEquals, afterBareTilde);
            afterBareTilde = bareTilde;
            if (tildeEnd) {
                end = tildeEnd;
                consumed = true;
            } else if (current_.kind == TokenKind.extendedGlobOpen) {
                end = readExtendedGlob(result, mem);
                consumed = true;
            } else if (current_.kind == TokenKind.charValue) {
                result.append(current_.text, true);
                end = lexer_.offset;
                consumed = true;
                advance();
            } else if (current_.kind == TokenKind.stringValue) {
                result.append(current_.text, true);
                end = lexer_.offset;
                consumed = true;
                advance();
            } else if (current_.kind == TokenKind.doubleQuoted) {
                if (preserveArrays) evaluateDoubleQuoted(current_.text, mem, QuoteContext.doubleQuoted, &result);
                else result.append(evaluateDoubleQuoted(current_.text, mem), true);
                end = lexer_.offset;
                consumed = true;
                advance();
            } else if (isProcessSubstitution(current_.kind)) {
                lastWordStatic_ = false;
                appendProcessSubstitution(current_, mem, result);
                end = lexer_.offset;
                consumed = true;
                advance();
            } else if (current_.kind == TokenKind.backtickSubstitution) {
                // The lossless parser reads the original capture body.
                // Execution instead decodes backtick escapes before parsing.
                auto command = sourceRewrite_ is null && sourceTokenTape_ is null ? current_.text :
                    source_[current_.offset + 1 .. lexer_.offset - 1];
                result.append(backtickOutput(command, mem), false, true);
                end = lexer_.offset;
                consumed = true;
                advance();
            } else if (current_.kind == TokenKind.dollar && (!regex || regexDollarIsExpansion(current_.offset))) {
                lastWordStatic_ = false;
                auto start = current_.offset;
                size_t substitutionEnd;
                appendScalarSubstitution(mem, substitutionEnd, result, preserveArrays);
                bool quoted = start + 1 < source_.length && (source_[start + 1] == '"' || source_[start + 1] == '[');
                if (quoted && substitutionEnd - start >= 7 && source_[start + 1 .. start + 4] == "\"\"\"")
                    tripleQuoted = true;
                end = substitutionEnd;
                consumed = true;
            } else {
                if (regex) {
                    if (part.kind == TokenKind.leftParen) ++regexDepth;
                    if (part.kind == TokenKind.rightParen && regexDepth) --regexDepth;
                }
                end += literalTokenLength(current_);
                auto spelling = source_[current_.offset .. end];
                if (pattern || lexer_.atParameterWordTopLevel || lexer_.inExtendedGlobArm)
                    result.append(spelling, false);
                else result.appendLiteral(spelling);
                consumed = true;
                advance();
            }
            if (sourceParts !is null) *sourceParts ~= BraceWordPart(part, source_[part.offset .. end]);
        }
        if (regexDepth) throw new ParseError("Expected ) in regular expression group");
        if (!consumed) {
            throw new YshError(format("untranslated command word '%s' at byte %s",
                current_.text, current_.offset));
        }
        if (tripleQuoted && parts > 1) throw new ParseError("Unexpected parts after triple quoted string");
        if (hasBrace && parts > 1 && parserOptions_ !is null) {
            if (braceBalance && parserOptions_.get("parse_brace"))
                throw new ParseError("Word has unbalanced { }.  Maybe add a space or quote it like \\{");
        }
        if (parts > 1 && quoteCount && !allowQuotedJoin && parserOptions_ !is null &&
                parserOptions_.get("no_parse_word_join")) {
            const loneQuotedTail = quoteCount == 1 && quoteOffset == lastPart.offset;
            const plainQuote = source_[lastPart.offset] == '\'' || source_[lastPart.offset] == '"' ||
                source_[lastPart.offset] == '$';
            if (!loneQuotedTail || !plainQuote || pattern || lexer_.atParameterWordTopLevel ||
                    !acceptsQuotedAssignmentPrefix(source_[wordStart .. quoteOffset])) {
                auto error = new ParseError("Invalid quoted word part in YSH (OILS-ERR-17)");
                error.locate(source_, quoteOffset);
                throw error;
            }
        }
        lastWordTriple_ = tripleQuoted;
        if (sourceEnd !is null) *sourceEnd = end;
        return result;
    }

    private bool regexDollarIsExpansion(size_t offset) const {
        if (offset + 1 == source_.length) return false;
        auto next = source_[offset + 1];
        return asciiIdentifierContinue(next) || "?!@#$*-\"([{\'".indexOf(next) >= 0;
    }

    private size_t characterEscapeEnd(size_t start) const {
        if (start + 1 >= source_.length || source_[start] != '\\') {
            throw new YshError("invalid character escape span");
        }

        auto escape = source_[start + 1];
        if (escape == 'y' || escape == 'x') {
            return start + 4;
        }
        if (escape == 'u' && start + 2 < source_.length &&
                source_[start + 2] == '{') {
            auto position = start + 3;
            while (position < source_.length && source_[position] != '}') {
                ++position;
            }
            if (position >= source_.length) {
                throw new YshError("unterminated \\u{...} escape");
            }
            return position + 1;
        }
        return start + 2;
    }

    private size_t quotedTokenEnd(size_t start, char quote) const {
        auto position = start;
        bool backslashEscapes = quote == '"';

        // J8-style r'', u'', and b'' tokens include their one-byte prefix in
        // Token.offset. Triple-quoted forms use the complete ''' delimiter.
        if (position < source_.length && source_[position] != quote) {
            backslashEscapes = source_[position] != 'r';
            if (quote == '\'' && position + 3 < source_.length &&
                    source_[position + 1 .. position + 4] == "'''") {
                position += 4;
                while (position + 2 < source_.length) {
                    if (source_[position .. position + 3] == "'''") {
                        return position + 3;
                    }
                    ++position;
                }
                throw new YshError("unterminated triple-quoted command word");
            }
            ++position;
        }
        ++position; // opening quote

        while (position < source_.length) {
            if (backslashEscapes && source_[position] == '\\') {
                position += 2;
                continue;
            }
            if (source_[position] == quote) {
                return position + 1;
            }
            ++position;
        }
        throw new YshError("unterminated quoted command word");
    }

    package static size_t substitutionClose(string content,
            size_t openOffset, char open, char close) {
        int depth = 1;
        auto position = openOffset + 1;
        while (position < content.length) {
            auto ch = content[position];
            if (ch == '\\') {
                position += position + 1 < content.length ? 2 : 1;
                continue;
            }
            if (ch == '\'' || ch == '"') {
                auto quote = ch;
                ++position;
                while (position < content.length) {
                    if (content[position] == '\\') {
                        position += position + 1 < content.length ? 2 : 1;
                        continue;
                    }
                    if (content[position] == quote) {
                        ++position;
                        break;
                    }
                    ++position;
                }
                continue;
            }
            if (ch == open) {
                ++depth;
            } else if (ch == close) {
                --depth;
                if (depth == 0) {
                    return position;
                }
            }
            ++position;
        }
        throw new YshError("unterminated substitution in double-quoted word");
    }

    private string evaluateDoubleQuoted(string content, Memory mem,
            QuoteContext context = QuoteContext.doubleQuoted, ShellWord* word = null,
            QuotedRewritePart[]* rewriteParts = null) {
        bool plugin = context == QuoteContext.plugin;
        const parameterOperand = context == QuoteContext.parameter;
        const escapedQuote = context != QuoteContext.hereDocument && !plugin;
        const strictDollar = context == QuoteContext.expression ||
            (context != QuoteContext.templateText && parserOptions_ !is null && parserOptions_.get("no_parse_dollar"));
        const strictBackslash = context == QuoteContext.expression ||
            (context != QuoteContext.templateText && parserOptions_ !is null && parserOptions_.get("no_parse_backslash"));
        string result;
        bool scalarPart, arrayPart;
        void invalidLiteral(string message, size_t position, size_t length = 1) {
            auto error = new ParseError(message);
            if (source_.length && content.ptr >= source_.ptr &&
                    content.ptr + content.length <= source_.ptr + source_.length)
                error.locate(source_, cast(size_t)(content.ptr - source_.ptr) + position, length);
            throw error;
        }
        void appendArray(string[] elements) {
            if (scalarPart) word.append(result, true);
            word.appendArray(elements);
            result = "";
            scalarPart = false;
            arrayPart = true;
        }
        void appendFragments(ShellWord fragments) {
            foreach (fragment; fragments.fragments) {
                if (fragment.arrayPart) appendArray(fragment.elements);
                else { scalarPart = true; result ~= fragment.text; }
            }
        }
        size_t position;
        while (position < content.length) {
            auto ch = content[position];
            if (ch == '\\' && position + 1 < content.length) {
                auto next = content[position + 1];
                if (next == '\n') {
                    if (rewriteParts !is null)
                        *rewriteParts ~= QuotedRewritePart(QuotedRewriteKind.continuation, position, position + 2);
                    position += 2;
                    continue;
                }
                scalarPart = true;
                if (next == '$' || next == '`' || next == '\\' ||
                        (escapedQuote && next == '"') ||
                        (parameterOperand && next == '}')) {
                    // The rewriter visits escapes even inside double quotes,
                    // where the cursor stops just before the escape.
                    if (rewriteParts !is null)
                        *rewriteParts ~= QuotedRewritePart(QuotedRewriteKind.escape, position, position + 2);
                    result ~= next;
                    position += 2;
                    continue;
                }
                if (next != '"' && strictBackslash)
                    invalidLiteral("Invalid char escape in double quoted string (OILS-ERR-12)", position, 2);
                result ~= ch;
                ++position;
                continue;
            }

            if (parameterOperand && (ch == '"' || content[position .. $].startsWith("$'"))) {
                auto lexer = new Lexer(content, true, position, false, parserOptions_, [], 0, true,
                    ParameterWordMode.argument, documentPreview_, hereDocumentPolicy_);
                lexer.captureBoundaries = captureBoundaries_;
                auto token = lexer.next(&spliceSyntax_);
                if (token.kind == TokenKind.stringValue) {
                    result ~= token.text;
                    scalarPart = true;
                } else if (word is null) {
                    result ~= evaluateDoubleQuoted(token.text, mem);
                    scalarPart = true;
                } else {
                    ShellWord nested;
                    evaluateDoubleQuoted(token.text, mem, QuoteContext.doubleQuoted, &nested);
                    appendFragments(nested);
                }
                position = lexer.offset;
                continue;
            }

            if (ch == '`') {
                if (context == QuoteContext.expression ||
                        (parserOptions_ !is null && parserOptions_.get("no_parse_backticks")))
                    throw new ParseError("Backtick should be $(cmd) or \\` (no_parse_backticks, OILS-ERR-18)");
                auto start = position;
                auto command = readBacktickCommand(content, position, true);
                if (sourceRewrite_ !is null || sourceTokenTape_ !is null)
                    command = content[start + 1 .. position - 1];
                if (rewriteParts !is null) *rewriteParts ~= QuotedRewritePart(QuotedRewriteKind.backtick, start, position);
                result ~= backtickOutput(command, mem);
                scalarPart = true;
                continue;
            }

            if (ch == '$' && position + 1 < content.length &&
                    (asciiIdentifierStart(content[position + 1]) || "{[(0123456789?@!$#*-".indexOf(content[position + 1]) >= 0))
                lastWordStatic_ = false;

            if (word !is null && content[position .. $].startsWith("$@")) {
                appendArray(syntaxOnly_ ? [] : mem.shellArguments.dup);
                position += 2;
                continue;
            }

            if (ch == '$' && position + 1 < content.length &&
                    content[position + 1] == '{') {
                size_t close;
                try close = parameterExpansionClose(content, position + 1, true, parserOptions_,
                    &spliceSyntax_, hereDocumentPolicy_, documentPreview_, captureBoundaries_);
                catch (ExpressionHereDocumentError error) { throw error; }
                catch (YshError error) {
                    if (documentPreview_ !is null && hereDocumentPolicy_ == HereDocumentPolicy.disallow)
                        previewIncompleteParameter(content[position + 2 .. $], true, parserOptions_,
                            &spliceSyntax_, documentPreview_);
                    throw error;
                }
                auto parameter = content[position + 2 .. close];
                if (word !is null && isQuotedArrayParameter(parameter)) {
                    appendArray(syntaxOnly_ ? [] : quotedArray(parameter, mem));
                } else {
                    ParameterDefault expansion;
                    auto text = evaluateBracedParameter(parameter, mem, true,
                        word is null ? null : &expansion);
                    if (expansion.selected && word !is null) {
                        appendFragments(expansion.word);
                    } else {
                        scalarPart = true;
                        result ~= text;
                    }
                }
                if (rewriteParts !is null)
                    *rewriteParts ~= QuotedRewritePart(QuotedRewriteKind.braced, position, close + 1);
                position = close + 1;
                continue;
            }

            scalarPart = true;
            if (ch == '$' && position + 1 < content.length &&
                    content[position + 1] == '[') {
                auto close = substitutionClose(content, position + 1, '[', ']');
                auto expression = content[position + 2 .. close];
                if (parserOptions_ !is null && !parserOptions_.get("parse_ysh_expr_sub"))
                    result ~= arithmeticSubstitution(expression, mem);
                else if (syntaxOnly_) validateTestList(expression);
                else result ~= stringify(evaluateTestList(expression, mem));
                if (rewriteParts !is null)
                    *rewriteParts ~= QuotedRewritePart(QuotedRewriteKind.expression, position, close + 1);
                position = close + 1;
                continue;
            }

            if (ch == '$' && position + 1 < content.length &&
                    content[position + 1] == '(') {
                if (position + 2 < content.length && content[position + 2] == '(') {
                    auto end = shellArithmeticEnd(content, position + 1);
                    result ~= arithmeticSubstitution(content[position + 3 .. end - 2], mem);
                    if (rewriteParts !is null)
                        *rewriteParts ~= QuotedRewritePart(QuotedRewriteKind.expression, position, end);
                    position = end;
                    continue;
                }
                auto close = commandFragmentClose(content, position + 2, parserOptions_, &spliceSyntax_,
                    null, hereDocumentPolicy_ == HereDocumentPolicy.disallow ? documentPreview_ : null,
                    0, hereDocumentPolicy_, captureBoundaries_);
                auto command = content[position + 2 .. close];
                auto output = captureCommandOutput(command, mem);
                while (output.length != 0 && output[$ - 1] == '\n') {
                    output = output[0 .. $ - 1];
                }
                result ~= output;
                if (rewriteParts !is null)
                    *rewriteParts ~= QuotedRewritePart(QuotedRewriteKind.command, position, close + 1);
                position = close + 1;
                continue;
            }

            if (ch == '$' && position + 1 < content.length &&
                    "0123456789?!@#$*-".indexOf(content[position + 1]) >= 0) {
                if (!syntaxOnly_) result ~= mem.simpleShellVariable(content[position + 1], true);
                if (rewriteParts !is null)
                    *rewriteParts ~= QuotedRewritePart(QuotedRewriteKind.simple, position, position + 2);
                position += 2;
                continue;
            }

            if (ch == '$' && position + 1 < content.length &&
                    asciiIdentifierStart(content[position + 1])) {
                auto nameStart = position + 1;
                auto nameEnd = nameStart + 1;
                while (nameEnd < content.length &&
                        asciiIdentifierContinue(content[nameEnd])) {
                    ++nameEnd;
                }
                if (!syntaxOnly_) result ~= mem.wordVariable(content[nameStart .. nameEnd]);
                if (rewriteParts !is null)
                    *rewriteParts ~= QuotedRewritePart(QuotedRewriteKind.simple, position, nameEnd);
                position = nameEnd;
                continue;
            }

            if (ch == '$' && strictDollar)
                invalidLiteral("Literal $ should be quoted like \\$", position);
            if (ch == '\\' && strictBackslash)
                invalidLiteral("Invalid char escape in double quoted string (OILS-ERR-12)", position);
            result ~= ch;
            ++position;
        }
        if (word !is null && (scalarPart || !arrayPart)) word.append(result, true);
        return result;
    }

    private static bool isQuotedArrayParameter(string parameter) {
        if (parameter == "@") return true;
        if (parameter.length <= 3 || !parameter.endsWith("[@]") || !asciiIdentifierStart(parameter[0]))
            return false;
        foreach (ch; parameter[1 .. $ - 3]) if (!asciiIdentifierContinue(ch)) return false;
        return true;
    }

    private static string[] quotedArray(string parameter, Memory mem) {
        if (parameter == "@") return mem.shellArguments.dup;
        auto name = parameter[0 .. $ - 3];
        if (isDebugShellArray(name)) {
            import yshd.value : shellArrayValues;
            return shellArrayValues(mem.get(name));
        }
        if (name == "BASH_REMATCH") {
            string[] result;
            auto match = mem.regexMatch;
            if (match !is null) foreach (index, start; match.starts)
                result ~= start < 0 ? "" : match.subject[start .. match.ends[index]];
            return result;
        }
        // PIPESTATUS is synthesized and undefined arrays have zero elements
        // when nounset is off.
        if (name != "PIPESTATUS" && mem.getShellCell(name) is null && !mem.nounset) return [];
        auto value = name == "PIPESTATUS" ? mem.get(name) : mem.getShellValue(name);
        if (value.kind == ValueKind.stringValue) {
            if (mem.options.get("strict_array")) throw new FatalRuntimeError("Can't index string with @");
            return [value.stringValue];
        }
        if (value.kind != ValueKind.bashArrayValue && value.kind != ValueKind.bashAssocValue)
            throw new YshTypeError("Shell array expansion expects BashArray or BashAssoc");
        import yshd.value : shellArrayValues;
        return shellArrayValues(value);
    }

    private struct ParameterDefault {
        ShellWord word;
        bool selected;
    }

    private struct ParameterTest {
        char operation = '\0';
        bool colon;
        string argument;
    }

    private static ParameterTest parameterTest(string suffix) {
        bool colon = suffix.length && suffix[0] == ':';
        size_t offset = colon ? 1 : 0;
        if (offset == suffix.length || "-+=?".indexOf(suffix[offset]) < 0)
            return ParameterTest.init;
        return ParameterTest(suffix[offset], colon, suffix[offset + 1 .. $]);
    }

    private struct ParameterOperand {
        bool defined;
        string text;
        string[] values;
        bool array;
        bool star;
    }

    private struct ParameterReference {
        string name;
        string subscript;
        ShellArithmetic index;
        bool positional;
        bool special;

        bool wholeArray() const { return subscript == "@" || subscript == "*"; }
    }

    private struct ReferenceValue {
        ParameterOperand operand;
        Value array;
        void delegate(string) assignValue;
    }

    private enum ParameterConversion { none, quote, prompt, attributes }

    private static ParameterConversion parameterConversion(string suffix) {
        switch (suffix) {
        case "@Q": return ParameterConversion.quote;
        case "@P": return ParameterConversion.prompt;
        case "@a": return ParameterConversion.attributes;
        default: return ParameterConversion.none;
        }
    }

    // Runtime reference text has the VarOf grammar. Leave the tail to the
    // caller, which accepts a suffix only when it came from source syntax.
    private ParameterReference parseParameterReference(string source, out size_t end) {
        if (!source.length) throw new ParseError("Expected a parameter reference");
        auto first = source[0];
        bool positional = first >= '0' && first <= '9';
        bool special = "@*?-$!#".indexOf(first) >= 0;
        if (!positional && !special && !asciiIdentifierStart(first))
            throw new ParseError("Expected a parameter name or number");
        end = 1;
        if (positional) {
            while (end < source.length && source[end] >= '0' && source[end] <= '9') ++end;
        } else if (!special) {
            while (end < source.length && asciiIdentifierContinue(source[end])) ++end;
        }
        ParameterReference result;
        result.name = source[0 .. end];
        result.positional = positional;
        result.special = special;
        if (end < source.length && source[end] == '[') {
            auto close = substitutionClose(source, end, '[', ']');
            result.subscript = source[end + 1 .. close];
            if (!result.wholeArray()) {
                auto index = result.subscript.strip();
                if (!index.length || index == "@") throw new ParseError("Expected a shell array index");
                result.index = parseShellArithmetic(result.subscript, parserOptions_);
            }
            end = close + 1;
        }
        return result;
    }

    private static Value indexedParameterValue(string[] values) {
        auto elements = new YshDict;
        foreach (index, value; values) elements.set(to!string(index), Value.str(value));
        return Value.shellArray(elements);
    }

    private ReferenceValue resolveParameterReference(ParameterReference reference,
            Memory mem, bool indirect, bool keys = false,
            ParameterConversion conversion = ParameterConversion.none, bool deferElements = false) {
        auto name = reference.name;
        Value* bound;
        Value temporary;
        void delegate(string) assignValue;
        if (reference.positional) {
            auto index = BigInt(0);
            foreach (digit; name) index = index * 10 + (digit - '0');
            if (mem.shellArgumentDefined(index)) {
                temporary = Value.str(mem.shellArgument(index));
                bound = &temporary;
            }
        } else if (reference.special) {
            if (name == "@" || name == "*") {
                temporary = indexedParameterValue(mem.shellArguments);
                bound = &temporary;
                if (!reference.subscript.length) reference.subscript = name;
            } else if (name != "!" || mem.lastBackgroundPid >= 0) {
                temporary = Value.str(mem.simpleShellVariable(name[0]));
                bound = &temporary;
            }
        } else {
            assignValue = (string text) { mem.setShellVar(name, Value.str(text)); };
            auto cell = mem.getShellCell(name);
            if (name == "LINENO" || name == "BASHPID") {
                temporary = Value.str(mem.wordVariable(name));
                bound = &temporary;
            } else if (name == "PIPESTATUS") {
                temporary = mem.get(name);
                bound = &temporary;
            } else if (isDebugShellArray(name)) {
                temporary = reference.subscript.length
                    ? mem.get(name)
                    : Value.str(mem.wordVariable(name));
                bound = &temporary;
            } else if (name == "BASH_REMATCH") {
                temporary = indexedParameterValue(quotedArray("BASH_REMATCH[@]", mem));
                bound = &temporary;
            } else if (cell !is null) bound = &cell.value;
            else bound = mem.environmentBinding(name);
        }
        ReferenceValue result;
        result.assignValue = assignValue;
        if (bound is null) return result;
        auto value = *bound;
        bool isArray = value.kind == ValueKind.bashArrayValue || value.kind == ValueKind.bashAssocValue;
        if (!isArray && value.kind != ValueKind.stringValue) {
            if (!reference.subscript.length && conversion == ParameterConversion.attributes) {
                result.operand.defined = true;
                return result;
            }
            if (conversion == ParameterConversion.quote || conversion == ParameterConversion.prompt)
                throw new FatalRuntimeError("Can't convert parameter of type " ~ kindName(value));
            throw new YshTypeError("Parameter reference expects Str or shell array");
        }
        if (isArray) result.array = value;
        if (reference.wholeArray()) {
            if (!isArray && mem.options.get("strict_array"))
                throw new FatalRuntimeError("Can't index string with " ~ reference.subscript);
            if (keys && !isArray) throw new YshTypeError("Cannot get shell array keys from a string");
            if (isArray) {
                result.operand = ParameterOperand(true, "", null, true, reference.subscript == "*");
                if (!deferElements)
                    result.operand.values = keys ? shellArrayKeys(value) : shellArrayValues(value);
                return result;
            }
        }
        if (reference.index !is null) {
            if (!isArray) throw new FatalRuntimeError("Can't index string with integer");
            auto key = evaluateReferenceIndex(reference.index, value, mem, indirect);
            bound = value.shellContainer.find(key);
            if (assignValue !is null)
                result.assignValue = (string text) { assignParameterElement(name, key, value.kind, mem, text); };
        } else if (isArray) {
            if (mem.options.get("strict_array"))
                throw new FatalRuntimeError("Array can't be referred to as a scalar: " ~ name);
            bound = value.shellContainer.find("0");
        }
        result.operand = ParameterOperand(bound !is null, bound is null ? "" : bound.stringValue);
        return result;
    }

    private static string evaluateReferenceIndex(ShellArithmetic index, Value array, Memory mem, bool indirect) {
        size_t[] disabled;
        if (indirect && !mem.options.get("eval_unsafe_arith")) {
            disabled = [ShellOptions.number("_allow_command_sub")];
            mem.options.push(disabled, false);
        }
        scope (exit) { if (disabled.length) mem.options.pop(disabled); }
        return index.evaluateIndex(array, mem);
    }

    private string convertParameter(ParameterReference reference, ReferenceValue resolved,
            string attributeName, ParameterConversion conversion, Memory mem,
            bool quoted, ParameterDefault* expansion) {
        auto operand = resolved.operand;
        if (!operand.defined && mem.nounset)
            throw new UnsetVariableError("Undefined parameter " ~ reference.name);
        if (!operand.defined && reference.wholeArray())
            operand = ParameterOperand(false, "", [], true, reference.subscript == "*");

        if (conversion == ParameterConversion.attributes) {
            string attributes;
            if (resolved.array.kind == ValueKind.bashArrayValue) attributes ~= 'a';
            else if (resolved.array.kind == ValueKind.bashAssocValue) attributes ~= 'A';
            if (attributeName.length) {
                if (auto cell = mem.rawCell(attributeName)) {
                    if (cell.readOnly) attributes ~= 'r';
                    if (cell.exported) attributes ~= 'x';
                    if (cell.nameRef) attributes ~= 'n';
                }
            }
            if (!operand.array) return attributes;
            string[] values = new string[operand.values.length];
            values[] = attributes;
            return parameterArrayResult(values, operand.star, quoted, mem, expansion);
        }

        string convert(string value) {
            return conversion == ParameterConversion.quote ? maybeShellQuote(value) : evaluateParameterPrompt(value, mem);
        }
        if (operand.array) {
            string[] values;
            foreach (value; operand.values) values ~= convert(value);
            return parameterArrayResult(values, operand.star, quoted, mem, expansion);
        }
        if (!operand.defined) return "";
        auto text = convert(operand.text);
        if (conversion == ParameterConversion.quote && !quoted && expansion !is null) {
            // Scalar @Q output is one quoted word even outside double quotes.
            expansion.selected = true;
            expansion.word.append(text, true);
        }
        return text;
    }

    private string evaluateParameterPrompt(string value, Memory mem) {
        import yshd.prompt_eval : evaluatePrompt;
        return evaluatePrompt(value, mem, (string source) {
            try {
                auto syntax = new ProgramParser("", true, returnMode_, false, mem.options,
                    null, false, false, &spliceSyntax_);
                syntax.evaluateDoubleQuoted(source, null, QuoteContext.plugin);
            } catch (YshError error) {
                return "<ERROR: Can't parse PS1: " ~ error.msg ~ ">";
            }
            auto parser = new ProgramParser("", false, returnMode_, false, mem.options,
                null, false, false, &spliceSyntax_);
            ShellWord word;
            parser.evaluateDoubleQuoted(source, mem, QuoteContext.plugin, &word);
            if (word.hasArray && mem.options.get("strict_array"))
                throw new FatalRuntimeError("Illegal array word part (strict_array)");
            return word.text();
        }, mem.helpBuiltin.shellLanguage);
    }

    private string evaluateParameterIndirection(string source, Memory mem, bool quoted,
            ParameterDefault* expansion) {
        size_t holderEnd;
        auto holder = parseParameterReference(source, holderEnd);
        auto suffix = source[holderEnd .. $];
        if (!holder.special && !holder.positional && !holder.subscript.length &&
                (suffix == "@" || suffix == "*")) {
            if (syntaxOnly_) return "";
            return parameterArrayResult(mem.shellVariableNamesStartingWith(holder.name), suffix == "*", quoted,
                mem, expansion);
        }
        auto test = parameterTest(suffix);
        auto conversion = parameterConversion(suffix);
        bool slice = suffix.length && suffix[0] == ':' && !test.operation;
        ShellArithmetic[2] sliceParts;
        if (slice) {
            if (parserOptions_ !is null && parserOptions_.get("no_parse_sh_arith"))
                throw new ParseError("Shell arithmetic slices are disabled (no_parse_sh_arith)");
            sliceParts = parseShellArithmeticSlice(suffix[1 .. $], parserOptions_);
        } else if (suffix.length && !test.operation && conversion == ParameterConversion.none &&
                !parameterTransformOperator(suffix[0])) {
            throw new YshError("Untranslated indirect parameter operation");
        }
        if (syntaxOnly_) {
            if (test.operation) return evaluateParameterTest(test, ParameterOperand.init, null, quoted, holder.name, expansion);
            if (!slice && conversion == ParameterConversion.none) parameterTransform(suffix, null);
            return "";
        }
        bool keys = holder.wholeArray() && !suffix.length;
        auto from = resolveParameterReference(holder, mem, false, keys).operand;
        if (keys) {
            if (!from.defined && mem.nounset) throw new UnsetVariableError("Undefined shell array " ~ holder.name);
            return parameterArrayResult(from.values, holder.subscript == "*", quoted, mem, expansion);
        }

        auto targetText = from.array ? from.values.join(" ") : from.text;
        ParameterReference target;
        try {
            size_t targetEnd;
            target = parseParameterReference(targetText, targetEnd);
            if (targetEnd != targetText.length) throw new ParseError("Unexpected text in parameter reference");
        } catch (YshError error) {
            throw new WordExpansionFailure("Invalid variable reference: " ~ error.msg);
        }
        auto resolved = resolveParameterReference(target, mem, true, false, conversion);
        if (conversion != ParameterConversion.none) {
            auto attributeName = !holder.special && !holder.positional ? holder.name : "";
            return convertParameter(target, resolved, attributeName, conversion, mem, quoted, expansion);
        }
        auto operand = resolved.operand;
        if (test.operation)
            return evaluateParameterTest(test, operand, mem, quoted, target.name, expansion, resolved.assignValue);
        if (!operand.defined && mem.nounset)
            throw new UnsetVariableError("Undefined indirect parameter " ~ target.name);
        if (!operand.defined && target.wholeArray())
            operand = ParameterOperand(false, "", [], true, target.subscript == "*");
        if (slice) return evaluateParameterSlice(operand, resolved.array, sliceParts, mem, quoted, expansion);
        if (operand.array)
            return evaluateParameterArrayTransform(operand.values, suffix, mem, operand.star, quoted, expansion);
        return parameterTransform(suffix, mem).apply(operand.text);
    }

    private string evaluateParameterSlice(ParameterOperand operand, Value array, ShellArithmetic[2] parts,
            Memory mem, bool quoted, ParameterDefault* expansion, bool positional = false) {
        import yshd.parameter_text : sliceParameterText;
        auto begin = parts[0].evaluate(mem);
        bool hasLength = parts[1] !is null;
        auto count = hasLength ? parts[1].evaluate(mem) : BigInt(0);
        if (!operand.array) return sliceParameterText(operand.text, begin, count, hasLength, mem);
        if (array.kind == ValueKind.bashAssocValue)
            throw new FatalRuntimeError("Can't slice associative arrays");
        if (hasLength && count < 0) throw new FatalRuntimeError("Array slice can't have negative length");
        string[] words;
        if (positional) {
            // Only a direct slice of $@ or $* counts $0, even for a negative
            // offset. A named array or an indirect reference starts at zero.
            auto length = BigInt(operand.values.length) + 1;
            if (begin < 0) begin += length;
            if (begin >= 0 && begin < length) {
                auto end = hasLength ? begin + count : length;
                if (end > length) end = length;
                if (begin < end && begin == 0) {
                    words ~= mem.argumentZero;
                    begin = 1;
                }
                if (begin < end) words ~= operand.values[to!size_t(begin - 1) .. to!size_t(end - 1)];
            }
        } else if (array.kind == ValueKind.bashArrayValue && array.shellContainer.length) {
            auto keys = shellArrayKeys(array);
            if (begin < 0) begin += BigInt(keys[$ - 1]) + 1;
            if (begin >= 0) foreach (key; keys) {
                if (hasLength && BigInt(words.length) >= count) break;
                if (BigInt(key) >= begin) words ~= array.shellContainer.find(key).stringValue;
            }
        }
        return parameterArrayResult(words, operand.star, quoted, mem, expansion);
    }

    private string evaluateParameterLength(string source, Memory mem) {
        import yshd.parameter_text : parameterLength;
        size_t end;
        auto reference = parseParameterReference(source, end);
        if (end != source.length) {
            auto error = new ParseError("Expected } after length expression");
            const test = parameterTest(source[end .. $]);
            error.locate(source, end, test.colon && test.operation ? 2 : 1);
            throw error;
        }
        if (reference.index !is null && parserOptions_ !is null && parserOptions_.get("no_parse_sh_arith"))
            throw new ParseError("POSIX shell arithmetic isn't allowed (no_parse_sh_arith)");
        if (syntaxOnly_) return "";
        if (source == "@" || source == "*") return to!string(mem.shellArguments.length);
        auto resolved = resolveParameterReference(reference, mem, false, false, ParameterConversion.none, true);
        if (!resolved.operand.defined && mem.nounset)
            throw new UnsetVariableError("Undefined parameter " ~ reference.name);
        if (resolved.operand.array) return to!string(resolved.array.shellContainer.length);
        return parameterLength(resolved.operand.text, reference.name, mem);
    }

    private string evaluateDirectSlice(string parameter, Memory mem, bool quoted, ParameterDefault* expansion) {
        if (parserOptions_ !is null && parserOptions_.get("no_parse_sh_arith"))
            throw new ParseError("Shell arithmetic slices are disabled (no_parse_sh_arith)");
        size_t end;
        auto reference = parseParameterReference(parameter, end);
        if (end >= parameter.length || parameter[end] != ':') throw new ParseError("Expected : before slice");
        auto parts = parseShellArithmeticSlice(parameter[end + 1 .. $], parserOptions_);
        if (syntaxOnly_) return "";
        if (end == 1 && (reference.name == "@" || reference.name == "*")) {
            auto args = ParameterOperand(true, "", mem.shellArguments, true, reference.name == "*");
            return evaluateParameterSlice(args, Value.init, parts, mem, quoted, expansion, true);
        }
        // Resolve the subscript once and before either bound, so arithmetic
        // side effects and unset errors happen in source order.
        auto resolved = resolveParameterReference(reference, mem, false, false, ParameterConversion.none, true);
        if (!resolved.operand.defined) {
            if (mem.nounset) throw new UnsetVariableError("Undefined parameter " ~ reference.name);
            if (reference.wholeArray())
                resolved.operand = ParameterOperand(false, "", [], true, reference.subscript == "*");
        }
        return evaluateParameterSlice(resolved.operand, resolved.array, parts, mem, quoted, expansion);
    }

    private static string parameterJoinSeparator(Memory mem) {
        if (auto ifs = mem.findDynamicCell("IFS")) {
            if (ifs.value.kind != ValueKind.stringValue)
                throw new FatalRuntimeError("IFS should be a string");
            import yshd.split : firstShellCharacter;
            return firstShellCharacter(ifs.value.stringValue);
        }
        return " ";
    }

    private static string parameterArrayResult(string[] values, bool star, bool quoted,
            Memory mem, ParameterDefault* expansion) {
        if (quoted && star) return mem is null ? "" : values.join(parameterJoinSeparator(mem));
        if (expansion !is null) {
            expansion.selected = true;
            expansion.word.appendArray(values, quoted);
        }
        return values.join(" ");
    }

    private ShellWord readParameterDefault(string source, Memory mem, bool syntaxOnly) {
        size_t end;
        auto result = readParameterWord(source, ParameterWordMode.argument, mem, syntaxOnly, end);
        // Literal bytes inside ${...:-word} split like substitution output.
        // Keep quoted fragments and defer filename expansion to the caller.
        foreach (ref fragment; result.fragments) if (!fragment.quoted) fragment.splitEligible = true;
        return result;
    }

    private string evaluateParameterTest(ParameterTest test, ParameterOperand operand, Memory mem,
            bool quoted, string name, ParameterDefault* expansion, void delegate(string) assignValue = null) {
        if (!quoted) readParameterDefault(test.argument, null, true);
        if (syntaxOnly_) {
            if (quoted) evaluateDoubleQuoted(test.argument, null, QuoteContext.parameter);
            return "";
        }
        bool useArgument = !operand.defined || (test.colon && !operand.text.length);
        if (operand.array) {
            useArgument = operand.values.length == 0;
            if (test.colon && operand.values.length) {
                if (quoted && operand.star && !parameterJoinSeparator(mem).length) {
                    useArgument = true;
                    foreach (value; operand.values) if (value.length) { useArgument = false; break; }
                } else useArgument = operand.values.length == 1 && !operand.values[0].length;
            }
        }
        if (test.operation == '+') useArgument = !useArgument;
        if (!useArgument) {
            if (operand.array) return parameterArrayResult(operand.values, operand.star, quoted, mem, expansion);
            return operand.text;
        }

        ShellWord argument;
        if (quoted) evaluateDoubleQuoted(test.argument, mem, QuoteContext.parameter, &argument);
        else argument = readParameterDefault(test.argument, mem, false);
        // The reference evaluates all argument parts before refusing a glob.
        if (argument.hasExtendedGlob) throw new FatalRuntimeError("Extended glob not allowed in this word");
        if (test.operation == '?' || test.operation == '=') {
            auto text = argument.text(false, parameterJoinSeparator(mem));
            if (test.operation == '?') {
                auto diagnostic = "Var " ~ name ~ (operand.defined ? " is empty" : " is unset");
                if (text.length) diagnostic ~= ": " ~ text;
                throw new FatalRuntimeError(diagnostic);
            }
            if (assignValue is null) throw new FatalRuntimeError("Can't assign to special variable");
            assignValue(text);
        }
        if (expansion is null) return argument.text();
        *expansion = ParameterDefault(argument, true);
        return "";
    }

    private string evaluateIndexedParameterTest(string name, string keySource, ParameterTest test,
            Memory mem, bool quoted, ParameterDefault* expansion) {
        if (!keySource.length) throw new ParseError("Shell array index cannot be empty");
        bool whole = keySource == "@" || keySource == "*";
        if (syntaxOnly_) {
            if (!whole) arithmeticSubstitution(keySource, null);
            return evaluateParameterTest(test, ParameterOperand.init, mem, quoted, name, expansion);
        }
        auto cell = mem.getShellCell(name);
        if (cell is null && name != "BASH_REMATCH") {
            return evaluateParameterTest(test, ParameterOperand.init, mem, quoted, name, expansion,
                (string text) { mem.setShellVar(name, Value.str(text)); });
        }
        auto value = name == "BASH_REMATCH" ? indexedParameterValue(quotedArray(name ~ "[@]", mem)) : cell.value;
        if (value.kind == ValueKind.stringValue) {
            if (!whole || mem.options.get("strict_array"))
                throw new FatalRuntimeError("Can't index string with " ~ (whole ? keySource : "integer"));
            return evaluateParameterTest(test, ParameterOperand(true, value.stringValue), mem, quoted, name, expansion,
                (string text) { mem.setShellVar(name, Value.str(text)); });
        }
        if (value.kind != ValueKind.bashArrayValue && value.kind != ValueKind.bashAssocValue)
            throw new YshTypeError("Shell indexed expansion expects BashArray or BashAssoc");
        if (whole) {
            import yshd.value : shellArrayValues;
            auto operand = ParameterOperand(true, "", shellArrayValues(value), true, keySource == "*");
            return evaluateParameterTest(test, operand, mem, quoted, name, expansion,
                (string text) { mem.setShellVar(name, Value.str(text)); });
        }
        auto key = evaluateShellIndex(keySource, value, mem, name);
        auto found = value.shellContainer.find(key);
        auto operand = ParameterOperand(found !is null, found is null ? "" : found.stringValue);
        return evaluateParameterTest(test, operand, mem, quoted, name, expansion,
            (string text) { assignParameterElement(name, key, value.kind, mem, text); });
    }

    private static void assignParameterElement(string name, string key, ValueKind kind, Memory mem, string text) {
        auto target = mem.getShellAssignmentCell(name);
        if (target is null || target.value.kind != kind)
            throw new FatalRuntimeError("Array binding changed during parameter assignment");
        if (target.readOnly) throw new FatalRuntimeError("Can't assign to readonly shell variable " ~ name);
        if (kind == ValueKind.bashArrayValue && key.startsWith("-"))
            throw new FatalRuntimeError("Invalid negative shell array index");
        target.value.shellContainer.set(key, Value.str(text));
    }

    private string evaluateBracedParameter(string parameter, Memory mem, bool quoted = false,
            ParameterDefault* parameterDefault = null) {
        // Oils recognizes zsh's flag syntax in inactive branches, but
        // refuses to evaluate it when the containing word actually runs.
        if (parameter.startsWith("(") && parameter.indexOf(')') > 1) {
            if (syntaxOnly_) return "";
            throw new FatalRuntimeError("zsh-style parameter expansion is unsupported");
        }
        if (hasParameterPrefix(parameter)) {
            if (parameter[0] == '#') return evaluateParameterLength(parameter[1 .. $], mem);
            return evaluateParameterIndirection(parameter[1 .. $], mem, quoted, parameterDefault);
        }
        if (parameter.length >= 3) {
            auto conversion = parameterConversion(parameter[$ - 2 .. $]);
            if (conversion != ParameterConversion.none) {
                size_t end;
                auto reference = parseParameterReference(parameter, end);
                if (end == parameter.length - 2) {
                    if (syntaxOnly_) return "";
                    auto resolved = resolveParameterReference(reference, mem, false, false, conversion);
                    auto attributeName = !reference.special && !reference.positional ? reference.name : "";
                    return convertParameter(reference, resolved, attributeName, conversion, mem, quoted,
                        parameterDefault);
                }
            }
        }
        if (parameter.length && "@*?!$#-".indexOf(parameter[0]) >= 0) {
            auto symbol = parameter[0];
            auto suffix = parameter[1 .. $];
            auto test = parameterTest(suffix);
            if (suffix.startsWith(":") && !test.operation)
                return evaluateDirectSlice(parameter, mem, quoted, parameterDefault);
            if (symbol != '@' && symbol != '*') {
                bool defined = !syntaxOnly_ && (symbol != '!' || mem.lastBackgroundPid >= 0);
                auto value = defined ? mem.simpleShellVariable(symbol, quoted) : "";
                if (test.operation)
                    return evaluateParameterTest(test, ParameterOperand(defined, value), mem, quoted,
                        "???", parameterDefault);
                if (!defined && !syntaxOnly_ && mem.nounset)
                    throw new UnsetVariableError("Undefined special parameter $!");
                if (!suffix.length) return value;
                if (!parameterTransformOperator(suffix[0])) throw new ParseError("Invalid special parameter operation");
                return parameterTransform(suffix, mem).apply(value);
            }
            bool star = symbol == '*';
            auto values = syntaxOnly_ ? [] : mem.shellArguments.dup;
            if (test.operation)
                return evaluateParameterTest(test, ParameterOperand(true, "", values, true, star), mem,
                    quoted, "???", parameterDefault);
            if (!suffix.length) return parameterArrayResult(values, star, quoted, mem, parameterDefault);
            if (parameterTransformOperator(suffix[0]))
                return evaluateParameterArrayTransform(values, suffix, mem, star, quoted, parameterDefault);
            throw new ParseError("Invalid special parameter operation");
        }
        size_t nameEnd;
        while (nameEnd < parameter.length && asciiIdentifierContinue(parameter[nameEnd])) ++nameEnd;
        bool positional = nameEnd && parameter[0] >= '0' && parameter[0] <= '9';
        if (nameEnd == 0 || (!positional && !asciiIdentifierStart(parameter[0])))
            throw new ParseError("unsupported braced parameter");
        auto name = parameter[0 .. nameEnd];
        auto suffixStart = nameEnd;
        if (nameEnd < parameter.length && parameter[nameEnd] == '[') {
            auto end = substitutionClose(parameter, nameEnd, '[', ']');
            suffixStart = end + 1;
            auto test = parameterTest(parameter[suffixStart .. $]);
            if (test.operation)
                return evaluateIndexedParameterTest(name, parameter[nameEnd + 1 .. end], test, mem,
                    quoted, parameterDefault);
        }
        // Slice separators belong to the arithmetic grammar: the colon in a
        // nested ?: expression cannot split the offset from the length.
        auto suffix = parameter[suffixStart .. $];
        if (suffix.startsWith(":") && !parameterTest(suffix).operation)
            return evaluateDirectSlice(parameter, mem, quoted, parameterDefault);
        if (nameEnd < parameter.length && parameter[nameEnd] == '[') {
            return evaluateIndexedParameter(parameter, nameEnd, mem, quoted, parameterDefault);
        }
        BigInt positionalIndex;
        if (positional) {
            foreach (ch; name) {
                if (ch < '0' || ch > '9') throw new ParseError("Invalid positional parameter");
                positionalIndex = positionalIndex * 10 + (ch - '0');
            }
        }
        string parameterValue() {
            if (syntaxOnly_) return "";
            if (!positional) return mem.wordVariable(name);
            return positionalIndex == 0 ? mem.argumentZero : mem.shellArgument(positionalIndex);
        }
        if (nameEnd == parameter.length) return parameterValue();
        char operation = parameter[nameEnd];
        // osh/word_parse.py constructs suffix_op.Static but the reference
        // evaluator stops there. D accepts a literal HTML filter or one
        // printf field. No quote removal, substitution or command execution.
        if (operation == '|') {
            import yshd.parameter_text : escapeHtmlParameter;
            if (suffix != "|html") throw new ParseError("Expected the static html filter");
            return syntaxOnly_ ? "" : escapeHtmlParameter(parameterValue());
        }
        if (operation == ' ') {
            import yshd.printf_osh : formatParameter;
            try return formatParameter(suffix[1 .. $], parameterValue(), syntaxOnly_ ? null : mem);
            catch (UsageError error) { throw new ParseError(error.msg); }
        }
        auto test = parameterTest(parameter[nameEnd .. $]);
        if (test.operation) {
            if (syntaxOnly_) return evaluateParameterTest(test, ParameterOperand.init, mem, quoted,
                name, parameterDefault);
            auto cell = mem.getShellCell(name);
            auto environmentValue = mem.environmentBinding(name);
            bool defined = positional ? mem.shellArgumentDefined(positionalIndex) :
                cell !is null || environmentValue !is null;
            if (!positional && cell !is null && (cell.value.kind == ValueKind.bashArrayValue ||
                    cell.value.kind == ValueKind.bashAssocValue)) {
                if (mem.options.get("strict_array"))
                    throw new FatalRuntimeError("Array can't be referred to as a scalar: " ~ name);
                defined = cell.value.shellContainer.contains("0");
            }
            auto operand = ParameterOperand(defined, defined ? parameterValue() : "");
            return evaluateParameterTest(test, operand, mem, quoted, name, parameterDefault,
                positional ? null : (string text) { mem.setShellVar(name, Value.str(text)); });
        }
        auto value = parameterValue();
        if (!parameterTransformOperator(operation))
            throw new YshError("untranslated parameter operation");
        return parameterTransform(parameter[nameEnd .. $], mem).apply(value);
    }

    private string evaluateIndexedParameter(string parameter, size_t nameEnd, Memory mem,
            bool quoted, ParameterDefault* expansion) {
        auto close = substitutionClose(parameter, nameEnd, '[', ']');
        auto key = parameter[nameEnd + 1 .. close];
        if (!key.length) throw new ParseError("Shell array index cannot be empty");
        auto suffix = parameter[close + 1 .. $];
        if (suffix.length && !parameterTransformOperator(suffix[0]))
            throw new ParseError("Invalid shell array parameter operation");
        bool whole = key == "@" || key == "*";
        if (syntaxOnly_) {
            if (!whole) {
                size_t end;
                readParameterWord(key, ParameterWordMode.argument, null, true, end);
            }
            parameterTransform(suffix, null);
            return "";
        }

        auto name = parameter[0 .. nameEnd];
        auto cell = mem.getShellCell(name);
        if (cell is null && name != "PIPESTATUS" && name != "BASH_REMATCH") {
            if (mem.nounset) throw new UnsetVariableError("Undefined shell array " ~ name);
            if (whole) return evaluateParameterArrayTransform([], suffix, mem, key == "*", quoted, expansion);
            return parameterTransform(suffix, mem).apply("");
        }

        auto value = name == "PIPESTATUS" ? mem.get(name) :
            name == "BASH_REMATCH" ? indexedParameterValue(quotedArray(name ~ "[@]", mem)) : cell.value;
        if (value.kind == ValueKind.stringValue) {
            if (!whole || mem.options.get("strict_array"))
                throw new FatalRuntimeError("Can't index string with " ~ key);
            return parameterTransform(suffix, mem).apply(value.stringValue);
        }
        if (value.kind != ValueKind.bashArrayValue && value.kind != ValueKind.bashAssocValue)
            throw new YshTypeError("Shell indexed expansion expects BashArray or BashAssoc");
        if (whole) {
            import yshd.value : shellArrayValues;
            return evaluateParameterArrayTransform(shellArrayValues(value), suffix, mem, key == "*", quoted,
                expansion);
        }
        key = evaluateShellIndex(key, value, mem, name);
        string element;
        if (auto found = value.shellContainer.find(key)) element = found.stringValue;
        else if (mem.nounset) throw new UnsetVariableError("Undefined shell array element");
        return parameterTransform(suffix, mem).apply(element);
    }

    private ShellWord readParameterWord(string source, ParameterWordMode mode, Memory mem,
            bool syntaxOnly, out size_t end, TildeMode tildeMode = TildeMode.leading,
            BraceWordPart[]* sourceParts = null) {
        auto parser = new ProgramParser(source, syntaxOnly, returnMode_, true,
            parserOptions_, null, false, false, &spliceSyntax_, true, mode, false,
            hereDocumentPolicy_ == HereDocumentPolicy.disallow ? documentPreview_ : null, hereDocumentPolicy_);
        ShellWord word;
        if (parser.current_.kind != TokenKind.eof && parser.current_.kind != TokenKind.parameterSlash)
            word = parser.readScalarWord(mem, false, false, false, sourceParts, true, null, tildeMode);
        if (parser.current_.kind != TokenKind.eof && parser.current_.kind != TokenKind.parameterSlash)
            throw new ParseError("Unexpected token in parameter word");
        end = parser.current_.offset;
        return word;
    }

    private ShellWord readParameterPattern(string source, ParameterWordMode mode, Memory mem,
            bool syntaxOnly, out size_t end) {
        auto word = readParameterWord(source, mode, mem, syntaxOnly, end);
        if (!syntaxOnly && word.hasArray && mem.options.get("strict_array"))
            throw new FatalRuntimeError("This word should yield a string, but it contains an array");
        return word;
    }

    private static ParameterWordMode parameterReplacementMode(ref string source, out GlobReplaceMode mode) {
        mode = GlobReplaceMode.first;
        auto patternMode = ParameterWordMode.replacementPattern;
        if (source.length) {
            switch (source[0]) {
            case '/':
                mode = GlobReplaceMode.all;
                // With //, the next slash can itself be the pattern. Thus
                // ${x////replacement} replaces literal slashes.
                patternMode = ParameterWordMode.nonemptyReplacementPattern;
                source = source[1 .. $];
                break;
            case '#':
                mode = GlobReplaceMode.prefix;
                source = source[1 .. $];
                break;
            case '%':
                mode = GlobReplaceMode.suffix;
                source = source[1 .. $];
                break;
            default: break;
            }
        }
        return patternMode;
    }

    private GlobReplacer parseParameterReplacement(string source, Memory mem) {
        GlobReplaceMode mode;
        const patternMode = parameterReplacementMode(source, mode);
        size_t patternEnd;
        readParameterPattern(source, patternMode, null, true, patternEnd);
        auto replacement = patternEnd < source.length ? source[patternEnd + 1 .. $] : "";
        size_t wordEnd;
        readParameterPattern(replacement, ParameterWordMode.argument, null, true, wordEnd);
        if (syntaxOnly_) return null;

        // Oils evaluates the pattern before refusing an extended glob.
        auto pattern = readParameterPattern(source, patternMode, mem, false, patternEnd);
        if (pattern.hasExtendedGlob)
            throw new FatalRuntimeError("extended globs not supported in ${x//GLOB/}");
        auto value = readParameterPattern(replacement, ParameterWordMode.argument, mem, false, wordEnd);
        return new GlobReplacer(pattern.fnmatchPattern(), value.text(), mode);
    }

    private struct ParameterRemoval {
        string pattern;
        bool suffix, longest, glob;

        string apply(string value) const {
            if (!glob) {
                if (suffix && value.endsWith(pattern)) return value[0 .. $ - pattern.length];
                if (!suffix && value.startsWith(pattern)) return value[pattern.length .. $];
                return value;
            }
            import yshd.pattern : matchesFnmatchPattern;
            auto valueNul = value.indexOf('\0');
            if (valueNul >= 0) value = value[0 .. valueNul];
            foreach (count; 0 .. value.length + 1) {
                auto cut = longest ? value.length - count : count;
                auto position = suffix ? value.length - cut : cut;
                if (position < value.length && (cast(ubyte)value[position] & 0xc0) == 0x80) continue;
                auto candidate = suffix ? value[position .. $] : value[0 .. position];
                if (matchesFnmatchPattern(pattern, candidate, false))
                    return suffix ? value[0 .. position] : value[position .. $];
            }
            return value;
        }
    }

    private ParameterRemoval parameterRemoval(string source, Memory mem) {
        auto operation = source[0];
        bool longest = source.length > 1 && source[1] == operation;
        size_t end;
        auto word = readParameterPattern(source[longest ? 2 : 1 .. $], ParameterWordMode.argument,
            mem, syntaxOnly_, end);
        if (syntaxOnly_) return ParameterRemoval.init;
        auto pattern = word.fnmatchPattern();
        bool glob = word.hasExtendedGlob;
        if (!glob) {
            // Quoted pattern bytes escaped by fnmatchPattern do not count as
            // metacharacters. A bare unmatched bracket is literal as well.
            bool bracket;
            for (size_t i = 0; i < pattern.length && !glob; ++i) {
                if (pattern[i] == '\\') ++i;
                else if (pattern[i] == '[') bracket = true;
                else glob = pattern[i] == '*' || pattern[i] == '?' || (pattern[i] == ']' && bracket);
            }
        }
        if (glob) {
            // Oils passes patterns through libc's C-string boundary.
            auto patternNul = pattern.indexOf('\0');
            if (patternNul >= 0) pattern = pattern[0 .. patternNul];
        } else {
            import yshd.pattern : unescapeGlob;
            pattern = unescapeGlob(pattern);
        }
        return ParameterRemoval(pattern, operation == '%', longest, glob);
    }

    private struct ParameterTransform {
        GlobReplacer replacer;
        ParameterRemoval removal;
        char letterCase = '\0';
        bool allLetters;

        string apply(string value) const {
            if (letterCase && value.length) {
                // The retained reference changes ASCII bytes only.
                import std.ascii : toLower, toUpper;
                auto changed = value.dup;
                foreach (ref ch; changed[0 .. allLetters ? changed.length : 1])
                    ch = letterCase == '^' ? toUpper(ch) : toLower(ch);
                return cast(string)changed;
            }
            return replacer is null ? removal.apply(value) : replacer.replace(value);
        }
    }

    private ParameterTransform parameterTransform(string suffix, Memory mem) {
        if (!suffix.length) return ParameterTransform.init;
        auto operator = suffix[0];
        if (operator == '/') return ParameterTransform(parseParameterReplacement(suffix[1 .. $], mem));
        if (operator == ',' || operator == '^') {
            bool allLetters = suffix.length > 1 && suffix[1] == operator;
            const operatorLength = allLetters ? 2 : 1;
            size_t end;
            auto word = readParameterPattern(suffix[operatorLength .. $], ParameterWordMode.argument,
                mem, syntaxOnly_, end);
            if (!syntaxOnly_ && (word.text().length || word.hasExtendedGlob))
                throw new FatalRuntimeError(suffix[0 .. operatorLength] ~ " can't have an argument");
            return ParameterTransform(null, ParameterRemoval.init, operator, allLetters);
        }
        return ParameterTransform(null, parameterRemoval(suffix, mem));
    }

    private string evaluateParameterArrayTransform(string[] values, string suffix, Memory mem,
            bool star, bool quoted, ParameterDefault* expansion) {
        if (suffix.length) {
            // Evaluate the operands once, even when there are no elements.
            auto transform = parameterTransform(suffix, mem);
            if (syntaxOnly_) return "";
            values = values.dup;
            foreach (ref value; values) value = transform.apply(value);
        }
        return parameterArrayResult(values, star, quoted, mem, expansion);
    }

    private static bool asciiIdentifierStart(char c) {
        return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z') || c == '_';
    }

    private static bool asciiIdentifierContinue(char c) {
        return asciiIdentifierStart(c) || (c >= '0' && c <= '9');
    }

    private static bool isCommandWordToken(TokenKind kind) {
        return isLiteralWordToken(kind) || isProcessSubstitution(kind) || kind == TokenKind.equal ||
            kind == TokenKind.tripleEqual || kind == TokenKind.notDoubleEqual || kind == TokenKind.approximateEqual ||
            kind == TokenKind.leftBracket || kind == TokenKind.rightBracket ||
            kind == TokenKind.plusPlus ||
            kind == TokenKind.slashSlash || kind == TokenKind.bang ||
            kind == TokenKind.comma ||
            kind == TokenKind.stringValue || kind == TokenKind.doubleQuoted ||
            kind == TokenKind.backtickSubstitution ||
            kind == TokenKind.charValue || kind == TokenKind.dollar ||
            kind == TokenKind.question || kind == TokenKind.extendedGlobOpen;
    }

    private void requireSpliceWordEnd(size_t end) {
        while (end + 1 < source_.length && source_[end .. end + 2] == "\\\n") end += 2;
        if (end < source_.length && " \t\r\n;|&)<>".indexOf(source_[end]) < 0)
            throw new ParseError("Unexpected token after array splice");
    }

    private bool mayContainSplice(size_t start) {
        if (!spliceSyntax_.enabled && !spliceSyntax_.reserveLiteral) return false;
        if (!spliceSearchInitialized_) {
            lastAtOffset_ = lastSyntaxByte(source_, '@');
            spliceSearchInitialized_ = true;
        }
        return cast(ptrdiff_t)start <= lastAtOffset_;
    }

    private bool hasLeadingAtWord() {
        auto start = current_.offset;
        if (!mayContainSplice(start)) return false;
        auto scanner = commandScannerAt(start);
        int depth;
        while (true) {
            auto token = scanner.next();
            if (token.kind == TokenKind.eof || (!depth && isEndStatement(token.kind))) return false;
            if (!depth && token.kind == TokenKind.at &&
                    (!token.offset || isCommandWhitespace(source_[start + token.offset - 1]))) return true;
            adjustDepth(depth, token);
        }
    }

    private string[] parseArraySplice(Memory mem, size_t* sourceEnd = null) {
        auto atOffset = current_.offset;
        advance();
        if (current_.offset != atOffset + 1) {
            throw new YshError("@ splice expression must follow '@' without whitespace");
        }
        if (current_.kind == TokenKind.leftParen) {
            size_t commandEnd;
            auto command = collectParenthesizedCommand("@ command substitution", commandEnd, true);
            requireSpliceWordEnd(commandEnd);
            if (sourceEnd !is null) *sourceEnd = commandEnd;
            return decodeSplitCommandOutput(captureCommandOutput(command, mem));
        }
        if (current_.kind == TokenKind.leftBracket) {
            size_t expressionEnd;
            auto expression = collectBracketedExpression("@ splice", expressionEnd, true);
            if (!expression.length) throw new ParseError("@ splice cannot be empty");
            requireSpliceWordEnd(expressionEnd);
            if (sourceEnd !is null) *sourceEnd = expressionEnd;
            if (syntaxOnly_) {
                validateTestList(expression);
                return [""];
            }
            return spliceArray(evaluateTestList(expression, mem));
        }
        requireSpliceWordEnd(current_.offset + current_.text.length);
        if (sourceEnd !is null) *sourceEnd = current_.offset + current_.text.length;
        auto value = Value.nullValue();
        if (!syntaxOnly_) {
            if (current_.text == "_process_sub_status" || current_.text == "_pipeline_status")
                value = mem.get(current_.text);
            else {
                auto cell = mem.getCell(current_.text);
                if (cell is null) throw new YshError("Undefined splice variable '" ~ current_.text ~ "'");
                value = cell.value;
            }
        }
        advance();
        if (syntaxOnly_) return [""];
        return spliceArray(value);
    }

    private void appendProcessSubstitution(Token token, Memory mem, ref ShellWord word) {
        auto source = token.text[2 .. $ - 1];
        .parseProgram(source, ReturnMode.shell, parserOptions_, null, false, false, false,
            &spliceSyntax_, null, HereDocumentPolicy.allowAtCaptureEnd, captureBoundaries_);
        if (syntaxOnly_ || mem.completingWord) {
            word.append(syntaxOnly_ ? "" : "__NO_PROCESS_SUB__", true);
            return;
        }
        if (mem.processSubstitutions is null)
            throw new FatalRuntimeError("Process substitution needs a command");
        auto path = mem.processSubstitutions.start(source, token.kind == TokenKind.processSubIn,
            (string body, Memory child) {
                .executeProgram(body, child, false, false, null, false, &spliceSyntax_,
                    false, HereDocumentPolicy.allowAtCaptureEnd);
                return child.lastStatus;
            });
        word.append(path, true);
    }

    private void appendScalarSubstitution(Memory mem, ref size_t endOffset, ref ShellWord word,
            bool preserveArrays = true) {
        auto dollarOffset = current_.offset;
        // Variable names remain identifiers even when they are command
        // keywords, for example $var and $for in test operands.
        if (dollarOffset + 1 < source_.length && asciiIdentifierStart(source_[dollarOffset + 1])) {
            endOffset = dollarOffset + 2;
            while (endOffset < source_.length && asciiIdentifierContinue(source_[endOffset])) ++endOffset;
            auto name = source_[dollarOffset + 1 .. endOffset];
            auto value = syntaxOnly_ ? "" : mem.wordVariable(name);
            lexer_.skipScalarExpansion(endOffset);
            advance();
            word.append(value, false, true);
            return;
        }
        if (dollarOffset + 2 < source_.length && source_[dollarOffset + 1 .. dollarOffset + 3] == "((") {
            endOffset = shellArithmeticEnd(source_, dollarOffset + 1);
            auto result = arithmeticSubstitution(source_[dollarOffset + 3 .. endOffset - 2], mem);
            lexer_.skipScalarExpansion(endOffset);
            advance();
            word.append(result, false, true);
            return;
        }
        if (dollarOffset + 1 < source_.length &&
                "0123456789?!@#$*-".indexOf(source_[dollarOffset + 1]) >= 0) {
            auto name = source_[dollarOffset + 1];
            endOffset = dollarOffset + 2;
            lexer_.skipScalarExpansion(endOffset);
            advance();
            // osh/word_eval.py:_JoinArray joins only quoted star. Unquoted
            // positional arguments split and glob in separate frames, just
            // like their braced forms. Scalar contexts keep their own rules.
            if (preserveArrays && (name == '@' || name == '*'))
                word.appendArray(syntaxOnly_ ? [] : mem.shellArguments.dup, false);
            else word.append(syntaxOnly_ ? "" : mem.simpleShellVariable(name), false, true);
            return;
        }
        if (source_[dollarOffset .. $].startsWith("${")) {
            endOffset = lexer_.offset;
            ParameterDefault parameterDefault;
            auto result = evaluateBracedParameter(source_[dollarOffset + 2 .. endOffset - 1], mem, false, &parameterDefault);
            advance();
            if (parameterDefault.selected) word.appendWord(parameterDefault.word);
            else word.append(result, false, true);
            return;
        }
        if (dollarOffset + 1 == source_.length || "\"([".indexOf(source_[dollarOffset + 1]) < 0) {
            if (parserOptions_ !is null && parserOptions_.get("no_parse_dollar")) {
                auto error = new ParseError("Literal $ should be quoted like \\$ (no_parse_dollar)");
                error.locate(source_, dollarOffset, 1);
                throw error;
            }
            endOffset = dollarOffset + 1;
            word.append("$", false);
            advance();
            return;
        }
        advance();
        if (current_.kind == TokenKind.doubleQuoted) {
            auto result = evaluateDoubleQuoted(current_.text, mem);
            endOffset = lexer_.offset;
            advance();
            word.append(result, true);
            return;
        }
        if (current_.kind == TokenKind.leftParen) {
            auto command = collectParenthesizedCommand("$ command substitution", endOffset, true);
            auto output = captureCommandOutput(command, mem);
            while (output.length != 0 && output[$ - 1] == '\n') {
                output = output[0 .. $ - 1];
            }
            word.append(output, false, true);
            return;
        }
        if (current_.kind == TokenKind.leftBracket) {
            auto expression = collectBracketedExpression("$ expression", endOffset);
            if (parserOptions_ !is null && !parserOptions_.get("parse_ysh_expr_sub")) {
                word.append(arithmeticSubstitution(expression, mem), true);
            } else if (syntaxOnly_) {
                validateTestList(expression);
                word.append("", true);
            } else {
                word.append(stringify(evaluateTestList(expression, mem)), true);
            }
            return;
        }
        throw new ParseError("$ substitution expects a quoted string, command or expression");
    }

    private string arithmeticSubstitution(string source, Memory mem) {
        if (parserOptions_ !is null && parserOptions_.get("no_parse_sh_arith"))
            throw new ParseError("Shell arithmetic substitutions are disabled (no_parse_sh_arith)");
        auto arithmetic = parseShellArithmetic(source, parserOptions_);
        if (syntaxOnly_) return "";
        import std.bigint : toDecimalString;
        return toDecimalString(arithmetic.evaluate(mem));
    }

    private string captureCommandOutput(string command, Memory mem, bool validate = false) {
        auto documentPolicy = hereDocumentPolicy_ == HereDocumentPolicy.disallow
            ? HereDocumentPolicy.disallow : HereDocumentPolicy.allowAtCaptureEnd;
        if (validate || syntaxOnly_ ||
                (hereDocumentPolicy_ == HereDocumentPolicy.disallow && command.indexOf("<<") >= 0)) {
            // Command substitution has its own CommandParser / VarChecker.
            .parseProgram(command, ReturnMode.shell, parserOptions_, null, false, false, false, &spliceSyntax_,
                null, documentPolicy, captureBoundaries_);
            if (syntaxOnly_) return "";
        }
        // Static completion substitutes a marker for unsubmitted input.
        // Registered completion actions run outside this word evaluation.
        if (mem.completingWord) return "__NO_COMMAND_SUB__";
        mem.requireImpure("Command subs");
        if (!mem.options.get("_allow_command_sub")) {
            auto reason = mem.options.get("_allow_process_sub") ? "eval_unsafe_arith is off"
                : "status wouldn't be checked (strict_errexit)";
            throw new FatalRuntimeError("Command subs not allowed here because " ~ reason);
        }
        auto result = captureSourceOutput(command, mem,
            (string source, Memory childMemory) {
                .executeProgram(source, childMemory, false, false, null, false, &spliceSyntax_, true, documentPolicy);
                return childMemory.lastStatus;
            });
        if (mem.options.get("command_sub_errexit") && mem.commandSubLastStatus != 0)
            throw new Errexit(mem.commandSubLastStatus,
                "Command Sub exited with status " ~ to!string(mem.commandSubLastStatus), mem.currentCommandLocation);
        return result;
    }

    private string backtickOutput(string command, Memory mem) {
        lastWordStatic_ = false;
        auto output = captureCommandOutput(command, mem, true);
        while (output.length && output[$ - 1] == '\n') output = output[0 .. $ - 1];
        return output;
    }

    private string collectParenthesizedCommand(string description,
            ref size_t endOffset, bool substitution = false) {
        if (current_.kind == TokenKind.leftParen && (substitution || hereDocumentPolicy_ == HereDocumentPolicy.disallow)) {
            const start = current_.offset + 1;
            auto close = commandFragmentClose(source_, start, parserOptions_, &spliceSyntax_,
                trackSyntaxCursor_ ? &scannedSyntax_ : null, documentPreview_, 0, hereDocumentPolicy_, captureBoundaries_);
            lexer_.skipScalarExpansion(close);
            advance();
            require(TokenKind.rightParen, ")");
            endOffset = close + 1;
            return source_[start .. close];
        }
        require(TokenKind.leftParen, "(");
        auto start = current_.offset;
        int depth;

        while (current_.kind != TokenKind.eof) {
            if (depth == 0 && current_.kind == TokenKind.rightParen) {
                auto command = source_[start .. current_.offset];
                endOffset = current_.offset + 1;
                advance();
                return command;
            }
            adjustDepth(depth, current_);
            advance();
        }
        throw new YshError("unterminated " ~ description);
    }

    private string collectBracketedExpression(string description, bool allowEmpty = false) {
        size_t ignored;
        return collectBracketedExpression(description, ignored, allowEmpty);
    }

    private string collectBracketedExpression(string description, ref size_t endOffset, bool allowEmpty = false) {
        if (current_.kind == TokenKind.leftBracket) lexer_.previewExpressionDelimiter();
        require(TokenKind.leftBracket, "[");
        auto start = current_.offset;
        int depth;
        bool atomExpected = true;
        while (current_.kind != TokenKind.eof) {
            if (consumeDelimitedAtom(atomExpected)) continue;
            if (depth == 0 && current_.kind == TokenKind.rightBracket) {
                auto expression = strip(source_[start .. current_.offset]);
                endOffset = current_.offset + current_.text.length;
                advance();
                if (expression.length == 0 && !allowEmpty) {
                    throw new YshError(description ~ " cannot be empty");
                }
                return expression;
            }
            adjustDepth(depth, current_.kind);
            advance();
        }
        throw new YshError("unterminated " ~ description);
    }

    private string readLiteralWord(string errorMessage) {
        if (current_.kind == TokenKind.stringValue) {
            auto value = current_.text;
            advance();
            return value;
        }
        if (current_.kind == TokenKind.doubleQuoted) {
            auto value = current_.text;
            advance();
            return value;
        }

        if (!isLiteralWordToken(current_.kind)) {
            throw new YshError(errorMessage);
        }

        auto start = current_.offset;
        auto end = start;
        while (isLiteralWordToken(current_.kind) && current_.offset == end) {
            end += literalTokenLength(current_);
            advance();
        }
        return source_[start .. end];
    }

    private bool atRawWord(string spelling) const {
        if (current_.offset + spelling.length > source_.length ||
                source_[current_.offset .. current_.offset + spelling.length] != spelling) {
            return false;
        }
        auto end = current_.offset + spelling.length;
        return end == source_.length || isCommandWhitespace(source_[end]);
    }

    private void consumeRawWord(string spelling) {
        auto end = current_.offset + spelling.length;
        while (current_.kind != TokenKind.eof && current_.offset < end) {
            advance();
        }
        if (current_.offset < end) {
            throw new YshError(format("malformed '%s' write option", spelling));
        }
    }

    private static bool isCommandWhitespace(char c) {
        return c == ' ' || c == '\t' || c == '\n' || c == ';';
    }

    private static bool isLiteralWordToken(TokenKind kind) {
        switch (kind) {
        case TokenKind.name:
        case TokenKind.integer:
        case TokenKind.floating:
        case TokenKind.nullKeyword:
        case TokenKind.trueKeyword:
        case TokenKind.falseKeyword:
        case TokenKind.andKeyword:
        case TokenKind.orKeyword:
        case TokenKind.notKeyword:
        case TokenKind.inKeyword:
        case TokenKind.ifKeyword:
        case TokenKind.elifKeyword:
        case TokenKind.elseKeyword:
        case TokenKind.varKeyword:
        case TokenKind.constKeyword:
        case TokenKind.setvarKeyword:
        case TokenKind.setglobalKeyword:
        case TokenKind.funcKeyword:
        case TokenKind.procKeyword:
        case TokenKind.returnKeyword:
        case TokenKind.whileKeyword:
        case TokenKind.forKeyword:
        case TokenKind.caseKeyword:
        case TokenKind.esacKeyword:
        case TokenKind.breakKeyword:
        case TokenKind.continueKeyword:
        case TokenKind.minus:
        case TokenKind.plus:
        case TokenKind.dot:
        case TokenKind.ellipsis:
        case TokenKind.colon:
        case TokenKind.slash:
        case TokenKind.percent:
        case TokenKind.caret:
        case TokenKind.star:
        case TokenKind.starStar:
        case TokenKind.leftBracket:
        case TokenKind.rightBracket:
        case TokenKind.tilde:
            return true;
        default:
            return false;
        }
    }

    private static size_t literalTokenLength(Token token) {
        switch (token.kind) {
        case TokenKind.minus:
        case TokenKind.plus:
        case TokenKind.dot:
        case TokenKind.colon:
        case TokenKind.slash:
        case TokenKind.equal:
        case TokenKind.question:
            return 1;
        default:
            return token.text.length;
        }
    }

    private void parseShellControl(Memory mem) {
        auto keyword = current_;
        recordKeyword();
        advance();
        parseShellControlArguments(keyword, mem);
    }

    private void parseShellControlArguments(Token keyword, Memory mem) {
        BraceWordPart[] parts;
        const start = current_.offset;
        size_t end;
        auto words = readStaticControlWords(keyword, mem, retainSyntaxTree_ || sourceTokenTape_ !is null ? &parts : null,
            sourceTokenTape_ !is null ? &end : null);
        if (sourceTokenTape_ !is null && words.length) sourceTokenTape_.word(source_[start .. end], parts);
        if (retainSyntaxTree_) {
            auto fields = [SyntaxField("keyword", SyntaxNode.token(literalId(keyword.text), keyword.text))];
            if (words.length) {
                auto word = syntaxWord(parts, &syntaxCapture, SyntaxTilde.literal);
                if (word is null) return;
                fields ~= SyntaxField("arg_word", word);
            }
            syntaxCommands_ ~= SyntaxNode.record("command.ControlFlow", fields);
        }
        if (!syntaxOnly_) runShellControl(keyword.text, words, mem,
            mem.sourcePosition(source_, keyword.offset, keyword.text.length));
    }

    private string[] readStaticControlWords(Token keyword, Memory mem, BraceWordPart[]* sourceParts = null,
            size_t* sourceEnd = null) {
        if (isEndStatement(current_.kind)) return [];
        auto word = readScalarWord(mem, false, false, false, sourceParts, false, sourceEnd).text(syntaxOnly_);
        if (!isEndStatement(current_.kind)) {
            auto error = new ParseError("Unexpected argument to '" ~ keyword.text ~ "'");
            error.locate(source_, current_.offset, debugWordLength(source_, current_));
            throw error;
        }
        return [word];
    }

    private static void runShellControl(string keyword, string[] words, Memory mem, SourcePosition location) {
        bool loopControl = keyword == "break" || keyword == "continue";
        long value = loopControl ? 1 : mem.lastStatus;
        if (words.length) {
            if (!words[0].length && !mem.options.get("strict_control_flow")) value = 0;
            else try { value = to!int(words[0].strip()); }
            catch (Exception error) {
                import yshd.io_ysh : encodeJ8String;
                throw new FatalRuntimeError(keyword ~ " expected a small integer, got " ~ encodeJ8String(words[0]));
            }
        }
        if (!loopControl) {
            mem.trace.control(keyword, value, mem);
            if (keyword == "exit") throw new ShellExit(cast(int)value);
            throw new ProcReturn(cast(int)value & 255);
        }
        if (value < 1) throw new FatalRuntimeError("break/continue level must be at least 1");
        bool shouldBreak = keyword == "break";
        if (!mem.insideLoop()) {
            auto message = shouldBreak
                ? "break is only valid inside a loop"
                : "continue is only valid inside a loop";
            if (mem.options.get("strict_control_flow")) throw new FatalRuntimeError(message);
            mem.errorFile.writeln("warning: ", message);
            mem.lastStatus = 0;
            return;
        }
        mem.lastStatus = 0;
        mem.trace.control(keyword, value, mem);
        throw new LoopControl(shouldBreak, cast(size_t)value, location);
    }

    private string collectParenthesizedExpression(bool allowEmpty = false, size_t* close = null,
            bool keepParentheses = false) {
        const opening = current_.offset;
        if (current_.kind == TokenKind.leftParen) lexer_.previewExpressionDelimiter();
        require(TokenKind.leftParen, "(");
        auto start = current_.offset;
        auto end = start;
        int depth;
        bool atomExpected = true;

        while (current_.kind != TokenKind.eof) {
            if (consumeDelimitedAtom(atomExpected)) continue;
            if (depth == 0 && current_.kind == TokenKind.rightParen) {
                end = current_.offset;
                if (close !is null) *close = end;
                if (sourceTokenTape_ !is null) sourceTokenTape_.expressionSpan(source_[opening .. end + 1]);
                advance();
                auto expression = strip(source_[start .. end]);
                if (expression.length == 0 && !allowEmpty) {
                    throw new YshError("if condition cannot be empty");
                }
                return keepParentheses ? source_[opening .. end + 1] : expression;
            }
            end = current_.offset + current_.text.length;
            adjustDepth(depth, current_.kind);
            advance();
        }
        throw new YshError("unterminated if condition");
    }

    private string collectBlock(bool functionBody = false, bool previewArm = false, bool shellFunction = false) {
        const opening = current_.offset;
        require(TokenKind.leftBrace, "{");
        auto start = current_.offset;
        int depth = 1;
        bool atomExpected = true;
        bool commandStart = true;
        while (current_.kind != TokenKind.eof && depth != 0) {
            if (lexer_.expressionMode && consumeExpressionCommandFragment(atomExpected)) {
                commandStart = false;
                continue;
            }
            // Retained case patterns may contain bare braces. Let the case
            // parser consume those words before balancing block delimiters.
            if (commandStart && !lexer_.expressionMode && current_.kind == TokenKind.caseKeyword &&
                    completeCommandWord(source_, current_)) {
                scanCase();
                atomExpected = commandStart = false;
                continue;
            }
            atomExpected = expressionExpectsAtomAfter(current_.kind);
            auto token = current_;
            bool literalBrace = shellFunction && !commandStart && depth == 1 && parserOptions_ !is null &&
                !parserOptions_.get("parse_brace") && token.kind == TokenKind.rightBrace;
            commandStart = isEndStatement(token.kind) || token.kind == TokenKind.leftBrace ||
                isPipelineOperator(token.kind) || token.kind == TokenKind.andIf || token.kind == TokenKind.orIf ||
                (token.kind == TokenKind.name && (token.text == "do" || token.text == "then"));
            if (current_.kind == TokenKind.leftBrace) {
                ++depth;
            } else if (current_.kind == TokenKind.rightBrace && !literalBrace) {
                --depth;
                if (depth == 0) {
                    auto body = source_[start .. current_.offset];
                    lastBlockEnd_ = current_.offset + 1;
                    if (sourceTokenTape_ !is null) {
                        sourceTokenTape_.token(source_[opening .. opening + 1], "Lit_LBrace");
                        sourceTokenTape_.token(source_[current_.offset .. lastBlockEnd_], "Lit_RBrace");
                    }
                    advance();
                    return body;
                }
            }
            advance();
        }
        // Match collectDoBody. An unsubmitted closing brace should not
        // hide the command being edited from the completion parser.
        if (historyTrail_ !is null && historyTrail_.completing && start < source_.length)
            parseHistoryFragment(source_[start .. $], start, returnMode_, attributeScope_, multiline_);
        // A finished here-document can be checked at its terminator.
        // Other expressions in the open arm may still span more lines.
        if (previewArm) {
            foreach (ref document; lexer_.hereDocuments) {
                if (document.operatorOffset < start || document.unread || document.quoted ||
                        document.endOffset != source_.length) continue;
                try { evaluateDoubleQuoted(document.body, null, QuoteContext.hereDocument); }
                catch (YshError error) {
                    nestedSyntaxRestart_ = document.endOffset;
                    throw error;
                }
            }
        }
        if (functionBody) throw new YshError("unterminated function body");
        throw new ParseError("unterminated command block");
    }

    private void require(TokenKind kind, string spelling) {
        if (current_.kind != kind) {
            throw new ParseError(format("expected '%s' at byte %s", spelling, current_.offset));
        }
        advance();
    }

    /// Retain the original testlist slice. The expression parser owns commas
    /// and can distinguish a tuple from a list even when their values agree.
    private string collectRhs() {
        if (isEndStatement(current_.kind)) {
            throw new YshError("expected expression on right side of '='");
        }

        size_t start = current_.offset;
        size_t end = source_.length;
        int depth;
        bool atomExpected = true;

        while (current_.kind != TokenKind.eof) {
            if (consumeDelimitedAtom(atomExpected)) continue;
            if (depth == 0 && isEndStatement(current_.kind)) {
                end = current_.offset;
                break;
            }

            adjustDepth(depth, current_.kind);
            advance();
        }

        auto rhs = strip(source_[start .. end]);
        if (rhs.length == 0) {
            throw new YshError("expected expression on right side of '='");
        }

        return rhs;
    }

    private bool consumeExpressionCommandFragment(ref bool atomExpected) {
        if (!atomExpected || !opensExpressionCommandFragment(current_, source_)) return false;
        const start = current_.offset + 2;
        // Shell arithmetic has its own scanner and option checks.
        auto end = current_.kind == TokenKind.dollar && start < source_.length && source_[start] == '('
            ? shellArithmeticEnd(source_, start - 1)
            : commandFragmentClose(source_, start, parserOptions_, &spliceSyntax_,
                trackSyntaxCursor_ ? &scannedSyntax_ : null, documentPreview_) + 1;
        lexer_.skipScalarExpansion(end);
        advance();
        atomExpected = false;
        return true;
    }

    private bool consumeDelimitedAtom(ref bool atomExpected) {
        if (consumeExpressionCommandFragment(atomExpected)) return true;
        if (atomExpected && (current_.kind == TokenKind.slash ||
                (current_.kind == TokenKind.colon && lexer_.peek(&spliceSyntax_).kind == TokenKind.pipe))) {
            auto end = current_.offset + expressionAtomEnd(source_[current_.offset .. $], parserOptions_, &spliceSyntax_);
            while (current_.kind != TokenKind.eof && current_.offset < end) advance();
            atomExpected = false;
            return true;
        }
        atomExpected = expressionExpectsAtomAfter(current_.kind);
        return false;
    }

    private static void adjustDepth(ref int depth, Token token) {
        if (!token.wordBracket) adjustDepth(depth, token.kind);
    }

    private static void adjustDepth(ref int depth, TokenKind kind) {
        switch (kind) {
        case TokenKind.leftParen:
        case TokenKind.leftBracket:
        case TokenKind.leftBrace:
        case TokenKind.extendedGlobOpen:
            ++depth;
            break;
        case TokenKind.rightParen:
        case TokenKind.rightBracket:
        case TokenKind.rightBrace:
        case TokenKind.extendedGlobClose:
            --depth;
            if (depth < 0) {
                throw new ParseError("unbalanced delimiter");
            }
            break;
        default:
            break;
        }
    }

    private void checkCommandStart() {
        if (atRawWord("do") || atRawWord("done") || atRawWord("then") ||
                atRawWord("fi") || atRawWord("esac") || atRawWord("elif") || atRawWord("else"))
            throw new ParseError("Unexpected keyword at command start");
    }

    private void skipEndStatements(bool finishedCommand = false, bool beforeFirst = false) {
        while (current_.kind == TokenKind.newline ||
                current_.kind == TokenKind.semicolon) {
            if (beforeFirst && current_.kind == TokenKind.semicolon)
                throw new ParseError("Unexpected semicolon before command");
            if (current_.kind == TokenKind.newline &&
                    activeMemory_ !is null) {
                visibleAliases_ = activeMemory_.aliases.dup;
                if (finishedCommand && !fixedSpliceSyntax_) spliceSyntax_ = activeMemory_.options.spliceSyntax();
            }
            advance();
        }
    }

    private static bool isEndStatement(TokenKind kind) {
        return kind == TokenKind.newline ||
            kind == TokenKind.semicolon ||
            kind == TokenKind.eof;
    }

    private bool atProgramEnd() {
        auto remaining = new Lexer(source_, true, current_.offset, true, parserOptions_);
        remaining.multiline = multiline_;
        auto token = remaining.next(&spliceSyntax_);
        while (token.kind == TokenKind.newline || token.kind == TokenKind.semicolon) token = remaining.next(&spliceSyntax_);
        return token.kind == TokenKind.eof;
    }

    private void advance() {
        readingToken_ = true;
        current_ = nextCommandToken(lexer_, spliceSyntax_, source_);
        if (isProcessSubstitution(current_.kind)) {
            auto close = commandFragmentClose(source_, current_.offset + 2, parserOptions_, &spliceSyntax_,
                trackSyntaxCursor_ ? &scannedSyntax_ : null, documentPreview_, 0, hereDocumentPolicy_, captureBoundaries_);
            lexer_.skipScalarExpansion(close + 1);
            current_.text = source_[current_.offset .. close + 1];
        }
        readingToken_ = false;
    }
}

// Expressions and command words share interpolation and escape semantics.
string evaluateDoubleQuotedExpression(string content, Memory mem, const SpliceSyntax* spliceSyntax = null,
        HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow, bool expression = false) {
    auto parser = new ProgramParser("", false, ReturnMode.shell, false, mem.options, null, false, false,
        spliceSyntax, true, ParameterWordMode.none, false, null, hereDocumentPolicy);
    ShellWord word;
    parser.evaluateDoubleQuoted(content, mem, expression ? QuoteContext.expression : QuoteContext.templateText, &word);
    if (word.hasArray && mem.options.get("strict_array"))
        throw new FatalRuntimeError("Illegal array word part (strict_array)");
    return word.text();
}

string evaluateCommandSubstitution(string command, Memory mem, const SpliceSyntax* spliceSyntax = null,
        HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow) {
    auto parser = new ProgramParser("", false, ReturnMode.shell, false, mem.options, null, false, false,
        spliceSyntax, true, ParameterWordMode.none, false, null, hereDocumentPolicy);
    auto output = parser.captureCommandOutput(command, mem);
    while (output.length != 0 && output[$ - 1] == '\n') output = output[0 .. $ - 1];
    return output;
}

private string[] decodeSplitCommandOutput(string output) {
    import yshd.data_decode : DataDecodeError, decodeJ8Lines;
    try {
        return decodeJ8Lines(output);
    } catch (DataDecodeError error) {
        throw new StructuredError(4, error.msg, new YshDict());
    }
}

string[] evaluateSplitCommandSubstitution(string command, Memory mem, const SpliceSyntax* spliceSyntax,
        HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow) {
    return decodeSplitCommandOutput(evaluateCommandSubstitution(command, mem, spliceSyntax, hereDocumentPolicy));
}

private bool evaluateProgramSource(string source, Memory mem, bool validateAllLogicalLines = false,
        bool attributeScope = false, bool multiline = false,
        DescriptorScope redirectionOwner = null, bool suppressInitialTimeKeyword = false,
        const SpliceSyntax* spliceSyntax = null, bool commandSubstitution = false,
        HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow) {
    mem.registerSource(source);
    ProgramParser parser;
    try {
        parser = new ProgramParser(source, false, mem.returnMode, false, mem.options, null, attributeScope,
            multiline, spliceSyntax, true, ParameterWordMode.none, false, null, hereDocumentPolicy);
        parser.redirectionOwner_ = redirectionOwner;
        parser.suppressInitialTimeKeyword_ = suppressInitialTimeKeyword;
        parser.validateAllLogicalLines_ = validateAllLogicalLines;
        parser.execute(mem, commandSubstitution);
        return parser.executedCommand_;
    } catch (Errexit control) {
        if (mem.crashDump !is null)
            mem.crashDump.record(mem, control.diagnostic.length ? control.diagnostic :
                format("Command failed with status %s", control.status), control.location);
        throw control;
    } catch (YshError error) {
        if (cast(ParseError)error !is null || cast(LexError)error !is null)
            error.locate(source, parser is null ? 0 : parser.current_.offset);
        recordCrash(mem, error);
        throw error;
    }
}

void executeProgram(string source, Memory mem, bool attributeScope = false, bool multiline = false,
        DescriptorScope redirectionOwner = null, bool suppressInitialTimeKeyword = false,
        const SpliceSyntax* spliceSyntax = null, bool commandSubstitution = false,
        HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow) {
    // Batch and command-list evaluation return zero for an empty program.
    // Do this afterward so a first command's $? still sees its caller's status.
    if (!evaluateProgramSource(source, mem, false, attributeScope, multiline, redirectionOwner,
            suppressInitialTimeKeyword, spliceSyntax, commandSubstitution, hereDocumentPolicy)) mem.lastStatus = 0;
}

int executeStartupProgram(string source, Memory mem) {
    auto wasEvaluatingStartup = mem.evaluatingStartup;
    mem.evaluatingStartup = true;
    scope (exit) mem.evaluatingStartup = wasEvaluatingStartup;
    // An empty startup file succeeds without writing the status register.
    return evaluateProgramSource(source, mem) ? mem.lastStatus : 0;
}

void executeHeadlessProgram(string source, Memory mem) {
    // core/main_loop.py:Headless ignores the Batch status for an empty request.
    evaluateProgramSource(source, mem, true);
}

private struct InteractiveLine {
    size_t consumed;
    bool hasCommand;
    bool needsInput;
    string error;
}

private InteractiveLine previewInteractiveLine(string source, Memory mem, bool canReadMore) {
    auto documents = new HereDocumentPreview(source);
    auto syntax = new ProgramParser(source, true, mem.returnMode, false,
        mem.options, null, false, false, null, true, ParameterWordMode.none, true, documents);
    InteractiveLine line;
    try {
        syntax.advance();
        line.hasCommand = syntax.current_.kind != TokenKind.newline && syntax.current_.kind != TokenKind.eof;
        if (line.hasCommand) syntax.parseLogicalLine();
        line.consumed = syntax.lexer_.offset;
        line.needsInput = canReadMore && syntax.current_.kind == TokenKind.eof;
        if (!documents.missingThrough(line.consumed)) return line;
    } catch (YshError error) {
        auto failure = syntax.syntaxFailure();
        if (auto header = cast(ExpressionHereDocumentError) error) {
            auto offset = header.recoveryOffset(source);
            if (offset != size_t.max) failure = SyntaxCursor(offset, true);
        }
        line.consumed = failure.nextLine(source);
        line.hasCommand = false;
        line.error = error.msg;
        line.needsInput = canReadMore && failure.atEnd;
        if (!documents.missingBefore(line.consumed)) return line;
    }
    return InteractiveLine(source.length, false, canReadMore, missingHereDocument);
}

unittest {
    auto mem = new Memory(File.tmpfile(), File.tmpfile());
    mem.options.set("ysh:all", true);
    const prefix = "case ('x') {\n  ('y') {\n";
    // Report errors when the arm or document closes, even in a
    // nonmatching arm. A pending delimiter still requests continuation.
    const bad = prefix ~ "var bad =\n";
    auto closed = previewInteractiveLine(bad ~ "}\n", mem, true);
    assert(!closed.needsInput && closed.error.length);
    assert(closed.consumed == bad.length); // Recover after the offending line.
    const document = prefix ~ "cat <<END\n# \\r } '\nEND\n";
    auto finished = previewInteractiveLine(document, mem, true);
    assert(!finished.needsInput && finished.error.length);
    assert(finished.consumed == document.length);
    foreach (suffix; ["var list = :| x\n", "cat <<END\n", "cat <<'END'\n# \\r } '\nEND\n", "if (true) {\n"])
        assert(previewInteractiveLine(prefix ~ suffix, mem, true).needsInput, suffix);
}

struct InteractiveInputLine {
    string text;
    bool eof;
    bool rejected;
    bool interrupted;
}

string[] completeInteractiveLine(string line, size_t cursor, Memory mem, string pending = null) {
    auto parser = new ProgramParser("", false, ReturnMode.shell, false, mem.options);
    // Parse the complete logical prefix. Readline may only replace bytes
    // from the physical line it owns, up to the cursor.
    auto request = CompletionRequest(pending.length ? pending ~ line : line, pending.length + cursor);
    auto matches = parser.completionMatches(request, mem, pending.length);
    if (!pending.length) return matches;
    string[] visible;
    foreach (match; matches)
        if (match.startsWith(pending)) visible ~= match[pending.length .. $];
    return visible;
}

int executeInteractiveCommand(string source, Memory mem,
        scope InteractiveInputLine delegate(bool continuing, string pending) readLine = null, bool printStatus = false) {
    import yshd.interactive_prompt : runPromptCommand;

    if (readLine is null) mem.registerSource(source);
    int status;
    void reportStatus() {
        if (printStatus) mem.outputFile.writeln("STATUS\t", status);
    }
    size_t offset;
    size_t firstLine = 1;
    bool eof;
    bool interrupted;
    bool continuing;
    while (true) {
        // core/main_loop.py runs the hook before the next logical input,
        // including EOF and -i -c, never before a continuation prompt.
        if (!continuing) runPromptCommand(mem);
        continuing = false;
        if (offset == source.length) {
            if (readLine is null) { reportStatus(); break; }
            auto input = readLine(false, null);
            interrupted |= input.interrupted;
            if (input.rejected) { reportStatus(); continue; }
            source = input.text;
            eof = input.eof;
            offset = 0;
            if (!source.length) { reportStatus(); break; }
        }
        auto pending = source[offset .. $];
        auto parsed = previewInteractiveLine(pending, mem, readLine !is null && !eof);
        if (parsed.needsInput) {
            auto input = readLine(true, pending);
            interrupted |= input.interrupted;
            if (input.rejected) {
                foreach (ch; pending) if (ch == '\n') ++firstLine;
                source = null;
                reportStatus();
            } else {
                source = pending ~ input.text;
                continuing = true;
            }
            offset = 0;
            eof = input.eof;
            continue;
        }

        assert(parsed.consumed != 0);
        // One report per logical input, including empty lines and parse errors.
        // A hard exit skips the report. A top-level return ends the loop.
        scope (success) reportStatus();
        auto line = pending[0 .. parsed.consumed];
        offset += parsed.consumed;
        if (readLine !is null) {
            if (parsed.hasCommand && !mem.options.get("noexec")) mem.registerSource(line, firstLine);
            foreach (ch; line) if (ch == '\n') ++firstLine;
        }
        if (parsed.error !is null) {
            status = mem.lastStatus = 2;
            mem.diagnostic("ysh-d: " ~ parsed.error);
            continue;
        }
        if (!parsed.hasCommand) {
            mem.jobs.pollInteractive(mem);
            continue;
        }
        if (mem.options.get("noexec")) continue;
        if (interrupted) {
            // Without line editing, the reference reads through the complete
            // command, then consumes SIGINT before executing its first leaf.
            interrupted = false;
            status = mem.lastStatus = 130;
            continue;
        }
        scope (success) mem.jobs.pollInteractive(mem);
        // Execute the validated line and its here-documents without exposing
        // any following input to the executor's lexical lookahead.
        try {
            executeProgram(line, mem);
            status = mem.lastStatus;
        } catch (Errexit control) {
            status = mem.lastStatus = control.status;
            control.report(mem);
        } catch (ProcReturn control) {
            return status = mem.lastStatus = control.status;
        } catch (ParseError error) {
            throw error;
        } catch (LexError error) {
            throw error;
        } catch (YshError error) {
            status = mem.lastStatus = error.status;
            mem.diagnostic("ysh-d: " ~ error.msg);
        }
    }
    return status;
}

string renderInteractivePrompt(Memory mem) {
    auto hook = mem.getCell("renderPrompt");
    if (hook !is null && hook.value.kind == ValueKind.functionValue)
        return callPromptFunction(cast(YshFunction)hook.value.callableValue, mem);
    auto parser = new ProgramParser("", false, mem.returnMode, false, mem.options);
    return parser.evaluateParameterPrompt(mem.interactivePrompt(), mem);
}

/// The hook uses ordinary function evaluation with temporary shell registers.
/// Its returned string already contains the complete prompt.
private string callPromptFunction(YshFunction hook, Memory mem) {
    import yshd.interactive_prompt : PromptRegisters;

    auto optionNumbers = mem.options.pushExpression();
    scope (exit) mem.options.pop(optionNumbers);
    auto registers = PromptRegisters(mem);

    try {
        auto value = hook.invoke([mem.builtins.cells["io"].value], null, mem);
        if (value.kind == ValueKind.stringValue) return value.stringValue;
        return "<Error: renderPrompt() should return Str, got " ~ kindName(value) ~ "> ";
    } catch (Errexit error) {
        // This matches the hook's error boundary even when the caller has
        // disabled errexit or its normal error reporting.
        auto message = error.diagnostic.length ? error.diagnostic :
            "Command failed with status " ~ to!string(error.status);
        return "<Runtime error: " ~ message ~ ">";
    } catch (YshError error) {
        return "<Runtime error: " ~ error.msg ~ ">";
    } catch (ErrnoException error) {
        return "<I/O error: " ~ error.errnoMsg ~ ">";
    } catch (FileException error) {
        import core.stdc.string : strerror;
        auto message = error.errno ? to!string(strerror(cast(int)error.errno)) : error.msg;
        return "<I/O error: " ~ message ~ ">";
    } catch (ShellInterrupt) {
        return "<Ctrl-C>";
    }
}

struct HistoryWordSelections {
    string firstArgument;
    string lastWord;
    string arguments;
}

/// Keep the most recent simple command's original words, as osh/history.py
/// does with the command parser's trail. Parsing never executes a substitution.
HistoryWordSelections selectHistoryWords(string source, ShellOptions options) {
    auto trail = new HistoryWordTrail();
    try {
        auto parser = new ProgramParser(source, true, ReturnMode.shell, false, options);
        parser.historyTrail_ = trail;
        if (parser.current_.kind != TokenKind.eof && parser.current_.kind != TokenKind.newline)
            parser.parseLogicalLine();
    } catch (YshError) {
        // The reference retains words from commands parsed before a syntax error.
    }
    HistoryWordSelections result;
    auto words = trail.words;
    if (words.length) result.lastWord = source[words[$ - 1].start .. words[$ - 1].end];
    if (words.length > 1) {
        result.firstArgument = source[words[1].start .. words[1].end];
        result.arguments = source[words[1].start .. words[$ - 1].end];
    }
    return result;
}

void executeProcedureBody(string source, Memory mem, bool attributeScope = false, bool multiline = false,
        const SpliceSyntax* spliceSyntax = null, HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow) {
    try { executeProgram(source, mem, attributeScope, multiline, null, false, spliceSyntax, false, hereDocumentPolicy); }
    catch (LoopControl control) { throw new FatalRuntimeError("Unexpected break or continue across a procedure call"); }
}

/// Parse with no interpreter state. No command or expression is evaluated.
void parseProgram(string source, ReturnMode returnMode = ReturnMode.shell, ShellOptions options = null,
        VariableChecker variableChecker = null, bool attributeScope = false, bool multiline = false,
        bool suppressInitialTimeKeyword = false, const SpliceSyntax* spliceSyntax = null,
        HereDocumentPreview documentPreview = null,
        HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow,
        CaptureBoundaries captureBoundaries = null, SyntaxNode[]* tree = null, size_t* unsupportedTreeAt = null,
        SourceRewrite sourceRewrite = null, SourceTokenTape tape = null, bool inCommandList = false) {
    ProgramParser parser;
    try {
        if (captureBoundaries is null && documentPreview is null)
            captureBoundaries = new CaptureBoundaries(source, options);
        parser = new ProgramParser(source, true, returnMode, false, options, variableChecker, attributeScope,
            multiline, spliceSyntax, true, ParameterWordMode.none, false, documentPreview, hereDocumentPolicy,
            captureBoundaries);
        parser.suppressInitialTimeKeyword_ = suppressInitialTimeKeyword;
        parser.retainSyntaxTree_ = tree !is null;
        parser.groupSyntaxLines_ = unsupportedTreeAt !is null;
        parser.inCommandList_ = inCommandList;
        parser.sourceRewrite_ = sourceRewrite;
        parser.sourceTokenTape_ = tape;
        if (captureBoundaries !is null) parser.edits_ = captureBoundaries.edits;
        parser.parse();
        if (tree !is null) *tree = parser.syntaxCommands_;
        if (unsupportedTreeAt !is null) *unsupportedTreeAt = parser.firstUnsupportedSyntax_;
    } catch (ParseError error) {
        error.locate(source, parser is null ? 0 : parser.current_.offset);
        throw error;
    } catch (YshError error) {
        // Structural parsers do not execute code. Their diagnostics are parse
        // failures even when invoked by source, a function definition, or
        // dynamic noexec rather than the CLI's -n path.
        auto failure = new ParseError(error.msg);
        failure.sourceSpan = error.sourceSpan;
        failure.locate(source, parser is null ? 0 : parser.current_.offset);
        throw failure;
    }
}

/// The source tool changes only byte ranges observed by the command parser.
string rewriteShellSource(string source, ShellOptions options, bool clipToCursor = false) {
    auto rewrite = new SourceRewrite(source, clipToCursor);
    parseProgram(source, ReturnMode.shell, options, null, false, false, false,
        null, null, HereDocumentPolicy.allow, null, null, null, rewrite);
    return rewrite.finish();
}

SourceTokenReport sourceTokenReport(string source, ShellOptions options, string label, bool pathLabel) {
    if (!source.length) {
        const kind = pathLabel ? "source.MainFile" : label == "[ -c flag ]" ? "source.CFlag" :
            label.startsWith("-- ") ? "source.Synthetic" : "source.Stdin";
        return emptySourceTokenReport(kind, kind == "source.Synthetic" ? label[3 .. $] : label);
    }
    // The reference's lossless parser reads backtick command tokens
    // before consulting the execution-only restriction on shell words.
    auto backtickOption = [ShellOptions.number("no_parse_backticks")];
    if (options !is null) options.push(backtickOption, false);
    scope (exit) if (options !is null) options.pop(backtickOption);
    auto tape = new SourceTokenTape(source, options);
    parseProgram(source, ReturnMode.shell, options, null, false, false, false, null, null,
        HereDocumentPolicy.allow, null, null, null, null, tape);
    return tape.report();
}

/// Render only after the whole source has parsed and every command has a
/// supported node. Unsupported forms must not emit a plausible partial tree.
string syntaxTreeText(string source, ShellOptions options, size_t width = 80) {
    SyntaxNode[] commands;
    size_t unsupported;
    parseProgram(source, ReturnMode.shell, options, null, false, false, false, null, null,
        HereDocumentPolicy.allow, null, &commands, &unsupported);
    auto root = syntaxCommandList(commands);
    if (root is null) {
        auto error = new ParseError("Abbreviated syntax tree output is not yet translated for this command");
        error.locate(source, unsupported);
        throw error;
    }
    return formatSyntaxTree(root, width);
}

unittest {
    import std.algorithm.searching : count;
    import std.exception : assertThrown;
    auto ysh = new ShellOptions(true);
    auto osh = new ShellOptions();
    string tokens(string source, ShellOptions options = null) {
        return sourceTokenReport(source, options is null ? ysh : options, "[ -c flag ]", false).output;
    }
    assert(tokens("case (x) { (1) { : } }") == `
    0 KW_Case              'case'
    1 WS_Space             ' '
    2 Op_LParen            '('
    3 Expr_Name            'x'
    4 Op_RParen            ')'
    5 WS_Space             ' '
    6 Lit_LBrace           '{'
    7 WS_Space             ' '
    8 Op_LParen            '('
    9 Expr_DecInt          '1'
   10 Op_RParen            ')'
   11 Ignored_Space        ' '
   12 Lit_LBrace           '{'
   13 Ignored_Space        ' '
   14 Lit_Colon            ':'
   15 WS_Space             ' '
   16 Lit_RBrace           '}'
   17 WS_Space             ' '
   18 Lit_RBrace           '}'
   19 Eof_Real             ''
`[1 .. $]);
    auto mixed = tokens(`case (x) {
  # An expression pattern, then shell words and Eggex
  (\r) |
  (\n) { echo newline }
  *.c | *.h { echo source }
  / d+ / { echo number }
  (else) { case (y) { foo { echo other } } }
}`);
    assert(mixed.count("KW_Case") == 2 && mixed.count("Expr_Else") == 1);
    assert(mixed.count("Char_OneChar") == 2 && mixed.count("Arith_Slash") == 2);
    assert(mixed.count("Arith_Pipe") == 1 && mixed.count("Op_Pipe") == 1);
    assert(mixed.count("Lit_Pound") == 0 && mixed.count("Ignored_Comment") == 1);
    assert(tokens("case (x) { (1) { echo ok; } }", osh).count("KW_Case") == 1);
    assertThrown!ParseError(tokens("case (x) { (1) { echo bad } }", osh));
    assertThrown!ParseError(tokens("echo prior\ncase (x) { (1) | bad { echo mixed } }"));
    assertThrown!ParseError(tokens("case (x) { (else) { } }"));
    assertThrown!ParseError(tokens("case (x) { word { echo incomplete }"));
}

unittest {
    import std.algorithm.searching : count;

    auto yshOptions = new ShellOptions(true);
    auto ysh = syntaxTreeText("case (x) { (1) | (2) { echo number } *.[ch] { echo glob; } (else) { echo other } }",
        yshOptions);
    assert(ysh.indexOf("to_match:(case_arg.YshExpr e:(Var x))") >= 0);
    assert(ysh.indexOf("pattern:(pat.YshExprs exprs:[(Const Expr_DecInt _) (Const Expr_DecInt _)])") >= 0);
    assert(ysh.indexOf(`left:<Lit_Star "*">`) >= 0);
    assert(ysh.indexOf(`terminator:<Op_Semi ";">`) >= 0);
    assert(ysh.indexOf("pattern:(pat.Else)") >= 0);
    auto regex = syntaxTreeText("case (x) { / dot* ('.cc' | '.h') / { echo source } }", yshOptions);
    assert(regex.indexOf("left:<Arith_Slash />") >= 0 && regex.indexOf("pattern:(Eggex") >= 0);
    assert(regex.indexOf("left:...0x") >= 0 && regex.indexOf("(re.Alt") >= 0);
    assert(syntaxTreeText("proc p { case (x) { (1) { echo one } } }", yshOptions).count("command.Case") == 1);
    assert(syntaxTreeText("{ case (x) { (1) { echo one } } }", yshOptions).count("command.Case") == 1);
    assert(syntaxTreeText("while (true) { case (x) { (1) { echo one } } }", yshOptions).count("command.Case") == 1);
    assert(syntaxTreeText("case (x) { (1) { echo one } (2) { try { echo two } } }", yshOptions)
        .indexOf("block:(LiteralBlock") >= 0);

    auto oshOptions = new ShellOptions();
    auto osh = syntaxTreeText(`case "$x" in ([[:digit:]]|a) echo one ;& b[cd]) echo two ;;& *) ;; z) esac`,
        oshOptions);
    assert(osh.indexOf("to_match:(case_arg.Word w:(w (DQ ($ x))))") >= 0);
    assert(osh.indexOf("arms_start:<KW_In in>") >= 0);
    assert(osh.indexOf(`left:<Op_LParen "(">`) >= 0);
    assert(osh.indexOf(`middle:<Right_CasePat ")">`) >= 0);
    assert(osh.indexOf(`<KW_DLeftBracket "[[">`) >= 0);
    assert(osh.indexOf(`left:<Lit_ArrayLhsOpen "b[">`) >= 0);
    assert(osh.indexOf(`right:<Op_SemiAmp ";&">`) >= 0);
    assert(osh.indexOf(`right:<Op_DSemiAmp ";;&">`) >= 0);
    assert(osh.indexOf(`right:<Op_DSemi ";;">`) >= 0);
    assert(osh.indexOf("action:[]") >= 0 && osh.count("right:<Op_") == 3);
    assert(osh.indexOf("arms_end:<KW_Esac esac>") >= 0);
    assert(syntaxTreeText("case x in x) case y in y) echo yes;; esac;; esac", oshOptions)
        .count("command.Case") == 2);
    assert(syntaxTreeText("case x in esac", oshOptions).indexOf("arms:[]") >= 0);
}

unittest {
    import std.exception : assertThrown;
    auto options = new ShellOptions(true);
    assert(syntaxTreeText("cmd { echo hi; }", options) == `
(command.Simple
  blame_tok:<Lit_Chars cmd>
  more_env:[]
  words:[(w <Lit_Chars cmd>)]
  block:(LiteralBlock
    brace_group:(BraceGroup
      left:<Lit_LBrace "{">
      children:[
        (command.Sentence
          child:(C (w <Lit_Chars echo>) (w <Lit_Chars hi>))
          terminator:<Op_Semi ";">
        )
      ]
      right:<Lit_RBrace "}">
    )
    code_str:"      echo hi; "
  )
  is_last_cmd:F
)`[1 .. $]);
    auto pipeline = syntaxTreeText("echo α | foo >lit-sentinel { echo hi; }", options);
    assert(pipeline.indexOf(`code_str:"                              echo hi; "`) >= 0);
    auto stageDocuments = syntaxTreeText("foo { cat <<A\n$(bar { echo hi; })\nA\n} | cat <<B\n"
        ~ "$(bar { echo bye; })\nB\n", options);
    assert(stageDocuments.indexOf("(CommandList") < 0);
    assert(stageDocuments.indexOf(`code_str:"        echo hi; "`) >= 0);
    assert(stageDocuments.indexOf(`code_str:"        echo bye; "`) >= 0);
    auto typed = syntaxTreeText("foo ( ^(bar { echo hi; }) )", options);
    assert(typed.indexOf(`left_token:<Left_CaretParen "^("`) >= 0);
    assert(typed.indexOf(`code_str:"              echo hi; "`) >= 0);
    auto here = syntaxTreeText("foo { cat <<-EOF\n\t$(bar {\n\t\techo hi;\n\t})\n\tEOF\n}", options);
    assert(here.indexOf(`code_str:"        \n\t\techo hi;\n\t"`) >= 0);
    auto hay = syntaxTreeText("Foo { x = 42; }", options);
    assert(hay.indexOf("(NameType left:<Lit_Chars x> name:x)") >= 0);
    auto multiline = syntaxTreeText(`echo hi; foo { var x = $"""prefix ${a:-b}""" }`, options);
    assert(multiline.indexOf("Left_DollarTDoubleQuote") >= 0 && multiline.indexOf("suffix_op.Unary") >= 0);
    assertThrown!ParseError(syntaxTreeText(`echo hi; foo { var x = $"""prefix ${a:-b}"" }`, options));
}

unittest {
    import std.exception : assertThrown;
    auto options = new ShellOptions(true);
    assert(syntaxTreeText("echo ,(||) p@(a)", options) == `
(C
  (w <Lit_Chars echo>)
  (w
    (word_part.ExtGlob
      op:<ExtGlob_Comma ",(">
      arms:[(w) (w) (w)]
      right:<Right_ExtGlob ")">
    )
  )
  (w
    <Lit_Chars p>
    (word_part.ExtGlob
      op:<ExtGlob_At "@(">
      arms:[(w <Lit_Chars a>)]
      right:<Right_ExtGlob ")">
    )
  )
)`[1 .. $]);
    assertThrown!ParseError(syntaxTreeText("echo ,(a|,(b|c))", options));
}

unittest {
    import std.exception : assertThrown;
    auto options = new ShellOptions(true);
    assert(syntaxTreeText("cmd (42)", options) == `
(command.Simple
  blame_tok:<Lit_Chars cmd>
  more_env:[]
  words:[(w <Lit_Chars cmd>)]
  typed_args:(ArgList
    left:<Op_LParen "(">
    pos_args:[(Const Expr_DecInt _)]
    named_args:[]
    right:<Op_RParen ")">
  )
  is_last_cmd:F
)`[1 .. $]);

    auto typed = syntaxTreeText("key=value cmd (1 / 0, ...xs; flag=true, ...opts; body) > out", options);
    assert(typed.indexOf("more_env:[") >= 0 && typed.indexOf("(EnvPair") >= 0);
    assert(typed.indexOf("expr.Spread") >= 0 && typed.indexOf("name:<Expr_Name flag>") >= 0);
    assert(typed.indexOf(`semi_tok2:<Op_Semi ";">`) >= 0 && typed.indexOf("block_expr:(Var body)") >= 0);
    assert(typed.indexOf("redirects:[") > typed.indexOf("typed_args:"));
    auto lazyTree = syntaxTreeText("cmd [x + 1; flag=2]", options);
    assert(lazyTree.indexOf(`left:<Op_LBracket "[">`) >= 0 && lazyTree.indexOf(`right:<Op_RBracket "]">`) >= 0);
    auto named = syntaxTreeText("cmd (flag=2)", options);
    assert(named.indexOf("name:<Expr_Name flag>") >= 0 && named.indexOf("semi_tok:") < 0);
    auto commandClosure = syntaxTreeText("cmd (1;; ^(touch sentinel))", options);
    assert(commandClosure.indexOf("block_expr:(CommandSub") >= 0);
    assert(commandClosure.indexOf(`left_token:<Left_CaretParen "^(">`) >= 0);
    auto expressionClosure = syntaxTreeText("cmd (^[x + 1])", options);
    assert(expressionClosure.indexOf("expr.Literal") >= 0 && expressionClosure.indexOf("expr.Binary") >= 0);
    assertThrown!ParseError(syntaxTreeText("cmd(42)", options));
    assertThrown!ParseError(syntaxTreeText("cmd word ()", options));
    assertThrown!ParseError(syntaxTreeText("cmd (1;; body,)", options));
    assertThrown!ParseError(syntaxTreeText("cmd ((1))", options));
    assertThrown!ParseError(syntaxTreeText("cmd (^ (echo x))", options));
    assertThrown!ParseError(syntaxTreeText("cmd ($ (echo x))", options));
}

unittest {
    import std.exception : assertThrown;
    auto osh = new ShellOptions();
    assert(syntaxTreeText(`echo ${value:-fallback}`, osh) == `
(C
  (w <Lit_Chars echo>)
  (w
    (BracedVarSub
      left:<Left_DollarBrace "${">
      name_tok:<VSub_Name value>
      var_name:value
      suffix_op:(suffix_op.Unary
        op:<VTest_ColonHyphen ":-">
        arg_word:(w <Lit_Chars fallback>)
      )
      right:<Right_DollarBrace "}">
    )
  )
)`[1 .. $]);
    auto nested = syntaxTreeText(`echo "${x:+${y:-'a b'}}" "${x:?}" ${x?}`, osh);
    assert(nested.indexOf(`arg_word:(w (SQ "a b"))`) >= 0);
    assert(nested.indexOf(`arg_word:(rhs_word.Empty)`) >= 0);
    assert(nested.indexOf(`op:<VTest_QMark "?"> arg_word:(w)`) >= 0);
    auto transforms = syntaxTreeText(`echo ${!a[1]//p/q} ${x:}`, osh);
    assert(transforms.indexOf(`prefix_op:<VSub_Bang "!">`) >= 0);
    assert(transforms.indexOf(`bracket_op:(bracket_op.ArrayIndex expr:(w <Lit_Digits 1>))`) >= 0);
    assert(transforms.indexOf(`replace_mode:Lit_Slash`) >= 0);
    assert(transforms.indexOf(`suffix_op:(suffix_op.Slice begin:(arith_expr.EmptyZero))`) >= 0);
    auto capture = syntaxTreeText(`echo "${x:=$(printf b)}"`, new ShellOptions(true));
    assert(capture.indexOf(`op:<VTest_ColonEquals ":=">`) >= 0);
    assert(capture.indexOf(`child:(C (w <Lit_Chars printf>) (w <Lit_Chars b>))`) >= 0);
    auto composition = syntaxTreeText(`function run() {
        case ("${x:-name}") {
            (name) { cmd (${x:-'fallback value'}) }
            (else) { exit $1 }
        };
    }`, new ShellOptions(true));
    assert(composition.indexOf("(ShFunction") == 0);
    assert(composition.indexOf("to_match:(case_arg.YshExpr") >= 0);
    assert(composition.indexOf("arg_word:(w <Lit_Chars name>)") >= 0);
    assert(composition.indexOf(`arg_word:(w (SQ "fallback value"))`) >= 0);
    assert(composition.indexOf("arg_word:(w ($ 1))") >= 0);
    auto ysh = new ShellOptions(true);
    assertThrown!ParseError(syntaxTreeText(`var x = ${xs[2]}`, ysh));
    assert(syntaxTreeText(`var x = ${xs[@]}`, ysh).indexOf("bracket_op.WholeArray") >= 0);
    auto triple = syntaxTreeText(`var x = $"""prefix ${a:-b}"""`, ysh);
    assert(triple.indexOf("Left_DollarTDoubleQuote") >= 0 && triple.indexOf("arg_word:(w <Lit_Chars b>)") >= 0);
}

unittest {
    import std.exception : assertThrown;
    auto options = new ShellOptions(true);
    assert(syntaxTreeText("! false", options) == `
(command.Pipeline
  negated:<KW_Bang "!">
  children:[(C (w <Lit_Chars "false">))]
  ops:[]
)`[1 .. $]);
    assert(syntaxTreeText("true; false\necho hi", options) == `
(command.CommandList
  children:[
    (command.CommandList
      children:[
        (command.Sentence
          child:(C (w <Lit_Chars "true">))
          terminator:<Op_Semi ";">
        )
        (C (w <Lit_Chars "false">))
      ]
    )
    (C (w <Lit_Chars echo>) (w <Lit_Chars hi>))
  ]
)`[1 .. $]);
    // Parsing a call neither resolves the callee nor evaluates its arguments.
    auto tree = syntaxTreeText("call missing(1 / 0)", options);
    assert(tree.indexOf("(expr.FuncCall") >= 0 && tree.indexOf("<Arith_Slash />") >= 0);
    auto loop = syntaxTreeText(`for arg in one two; do echo "$arg"; done`, new ShellOptions());
    assert(loop.indexOf("iterable:(for_iter.Words") >= 0 && loop.indexOf(`semi_tok:<Op_Semi ";">`) >= 0);
    assertThrown!ParseError(syntaxTreeText("echo $((1 + 2)) | cat", options));
    auto arithmetic = syntaxTreeText("echo $((1 + 2))", new ShellOptions());
    assert(arithmetic.indexOf(`left:<Left_DollarDParen "$((">`) >= 0);
    assert(arithmetic.indexOf("(arith_expr.Binary") >= 0 && arithmetic.indexOf("right:(w <Lit_Digits 2>)") >= 0);
    assert(syntaxTreeText("echo $(ls)", options) == `
(C
  (w <Lit_Chars echo>)
  (w
    (CommandSub
      left_token:<Left_DollarParen "$(">
      child:(C (w <Lit_Chars ls>))
      right:<Eof_RParen ")">
    )
  )
)`[1 .. $]);
    auto expressionSub = syntaxTreeText(`echo "$[42]'abc"`, options);
    assert(expressionSub.indexOf(`left:<Left_DollarBracket "$[">`) >= 0);
    assert(expressionSub.indexOf(`<Lit_Chars "'abc">`) >= 0);
    auto tupleSplice = syntaxTreeText("write @[42, 43]", options);
    assert(tupleSplice.indexOf(`left:<Lit_AtLBracket "@[">`) >= 0);
    assert(tupleSplice.indexOf("left:<Expr_DecInt 42>") >= 0);
    auto multilineSub = syntaxTreeText("echo \"first\n$(echo between)\nlast\"", options);
    assert(multilineSub.indexOf(`<Lit_Chars "first\n">`) >= 0);
    assert(multilineSub.indexOf("(CommandSub") >= 0 && multilineSub.indexOf("<Lit_Chars last>") >= 0);
    auto yshIf = syntaxTreeText("echo $(if (true) { echo yes } elif (false) { echo no })", options);
    assert(yshIf.indexOf("child:(command.If") >= 0 && yshIf.indexOf("keyword:...0x1000") >= 0);
    assert(yshIf.indexOf("cond:(condition.YshExpr e:(Const Expr_True _))") >= 0);
    assert(yshIf.indexOf("keyword:<KW_Elif elif>") >= 0);
    auto shellIf = syntaxTreeText(`echo "$(if [ "$word" = key ]; then echo yes; else echo no; fi)"`, new ShellOptions());
    assert(shellIf.indexOf("cond:(List_of_command") >= 0 && shellIf.indexOf(`(w <Lit_Equals "=">)`) >= 0);
    assert(shellIf.indexOf("then_tok:...0x1001") >= 0 && shellIf.indexOf("else_kw:<KW_Else else>") >= 0);
    assert(shellIf.indexOf("fi_kw:<KW_Fi fi>") >= 0);
    assert(syntaxTreeText(">out", options) == `
(command.Redirect
  child:(command.NoOp)
  redirects:[
    (Redir op:<Redir_Great ">"> loc:(redir_loc.Fd fd:1) arg:(w <Lit_Chars out>))
  ]
)`[1 .. $]);
    auto redirected = syntaxTreeText("echo hello >out 2>&1", options);
    assert(redirected.indexOf("blame_tok:<Lit_Chars echo>") >= 0);
    assert(redirected.indexOf(`op:<Redir_GreatAnd ">&">`) >= 0);
    auto here = syntaxTreeText("cat <<-EOF\n\tline $word\n\tEOF\n", options);
    assert(here.indexOf(`op:<Redir_DLessDash "<<-">`) >= 0);
    assert(here.indexOf(`here_end_tok:<Undefined_Tok "EOF\n">`) >= 0);
    assert(here.indexOf("($ word)") >= 0);
    assert(syntaxTreeText("proc sample-name { echo hi }", options) == `
(Proc
  keyword:<KW_Proc proc>
  name:<Lit_Chars sample-name>
  sig:(proc_sig.Open)
  body:(BraceGroup
    left:<Lit_LBrace "{">
    children:[(C (w <Lit_Chars echo>) (w <Lit_Chars hi>))]
    right:<Lit_RBrace "}">
  )
)`[1 .. $]);
    auto procedure = syntaxTreeText("typed proc p(plain Str; data Dict[Str, List[Int]], ...args; " ~
        "flag Bool = true; block Command) {\n### help\nreturn $flag\n}", options);
    assert(procedure.indexOf("sig:(proc_sig.Closed") >= 0);
    assert(procedure.indexOf("rest_of:(RestParam blame_tok:<Expr_Name args> name:args)") >= 0);
    assert(procedure.indexOf("params:[(TypeExpr tok:<Expr_Name Int> name:Int)]") >= 0);
    assert(procedure.indexOf("default_val:(Const Expr_True _)") >= 0);
    assert(procedure.indexOf("block_param:(Param") >= 0);
    assert(procedure.indexOf(`doc_token:<Ignored_Comment " help">`) >= 0);
    assert(procedure.indexOf("arg_word:(w ($ flag))") >= 0);
    assert(syntaxTreeText("proc p { try { echo hi } }", options).indexOf("block:(LiteralBlock") >= 0);
    assert(syntaxTreeText("func f(a) { return (a) }", options) == `
(Func
  keyword:<KW_Func func>
  name:<Expr_Name f>
  positional:(ParamGroup params:[(Param blame_tok:<Expr_Name a> name:a)])
  body:(BraceGroup
    left:<Lit_LBrace "{">
    children:[(command.Retval keyword:<ControlFlow_Return return> val:(Var a))]
    right:<Lit_RBrace "}">
  )
)`[1 .. $]);
    assertThrown!ParseError(syntaxTreeText("func f() { return (1, 2) }", options));
    assertThrown!ParseError(syntaxTreeText("func f(a;) { return (a) }", options));
    assertThrown!ParseError(syntaxTreeText("func f(a = 1 if true else 2) { return (a) }", options));
    assert(syntaxTreeText("func f(a = (1 if true else 2)) { return (a) }", options)
        .indexOf("default_val:(expr.IfExp") >= 0);
}

unittest {
    auto options = new ShellOptions(true);
    auto assignment = syntaxTreeText("path=~/bin empty=", options);
    assert(assignment.indexOf("(command.ShAssignment") == 0);
    assert(assignment.indexOf("lhs:(sh_lhs.Name left:...0x1000 name:path)") >= 0);
    assert(assignment.indexOf("rhs:(rhs_word.Empty)") >= 0);
    auto environment = syntaxTreeText("path=~:/bin:~root echo key=value >~/out", options);
    assert(environment.indexOf("(command.Simple") == 0);
    assert(environment.indexOf(`left:<Lit_VarLike "path=">`) >= 0);
    assert(environment.indexOf(`<Lit_VarLike "key=">`) >= 0);
    assert(environment.indexOf("user_name:root") >= 0);
    assert(environment.indexOf("redirects:[") >= 0);
    auto tildes = syntaxTreeText(`echo ~123 ~12 ~root$x "~x" \~x`, options);
    assert(tildes.indexOf("user_name:123") >= 0);
    assert(tildes.indexOf(`<Lit_Tilde "~"> <Lit_Number 12>`) >= 0);
    assert(tildes.indexOf(`<Lit_Tilde "~"> <Lit_Chars root> ($ x)`) >= 0);
    assert(tildes.indexOf(`(DQ <Lit_Chars "~x">)`) >= 0);
    assert(tildes.indexOf("word_part.EscapedLiteral") >= 0);
    auto here = syntaxTreeText("cat <<~\nline\n~\n", options);
    assert(here.indexOf(`here_begin:(w <Lit_Tilde "~">)`) >= 0);
    assert(here.indexOf("word_part.TildeSub") < 0);
    auto redirected = syntaxTreeText("~/echo >out", options);
    assert(redirected.indexOf(`blame_tok:<Lit_Tilde "~">`) >= 0);
}

unittest {
    import core.sys.posix.unistd : getpid;
    import std.algorithm.searching : count;
    import std.exception : assertThrown;
    import std.file : exists, mkdir, rmdirRecurse, tempDir;
    import std.path : buildPath;

    auto directory = buildPath(tempDir(), format("grease-function-tokens-%s", getpid()));
    mkdir(directory);
    scope (exit) rmdirRecurse(directory);
    auto sentinel = buildPath(directory, "unwanted");
    foreach (ysh; [true, false]) {
        auto options = new ShellOptions(ysh);
        string tokens(string source) {
            return sourceTokenReport(source, options, "[ -c flag ]", false).output;
        }
        assert(tokens("f () { :; }") == `
    0 Lit_Chars            'f'
    1 WS_Space             ' '
    2 Op_LParen            '('
    3 Right_ShFunction     ')'
    4 WS_Space             ' '
    5 Lit_LBrace           '{'
    6 WS_Space             ' '
    7 Lit_Colon            ':'
    8 Op_Semi              ';'
    9 WS_Space             ' '
   10 Lit_RBrace           '}'
   11 Eof_Real             ''
`[1 .. $]);
        auto multiple = tokens("commit_index() { echo a; }\nfunction say-hi ( )\n{ commit_index; }\n");
        assert(multiple.count("Right_ShFunction") == 2 && multiple.count("KW_Function") == 1);
        auto redirected = tokens(format(`function run { echo $(touch "%s"); } >"%s"`, sentinel, sentinel));
        assert(redirected.count("KW_Function") == 1 && redirected.count("Right_ShFunction") == 0);
        assert(redirected.count("Lit_LBrace") == 1 && redirected.count("Lit_RBrace") == 1);
        assert(redirected.count("Eof_RParen") == 1 && redirected.count("Redir_Great") == 1);
        assert(!exists(sentinel));
        assertThrown!ParseError(tokens("echo before\nf() { echo incomplete"));
        assert(tokens("f() { cat; } <<EOF\nok\nEOF\n").count("Undefined_Tok") == 1);
        assert(tokens("f() { cat; } <<EOF; echo later\nok\nEOF\n").count("Undefined_Tok") == 1);
        assertThrown!ParseError(tokens("f() { cat; } <<EOF; echo later\nok\n"));
        assertThrown!ParseError(tokens("f() { }"));
        if (ysh) {
            assertThrown!ParseError(tokens("f() { echo $((1 + 2)); }"));
            assert(tokens("f() { echo ok }").count("Right_ShFunction") == 1);
            assert(tokens("ordinary (1)").count("Right_ShFunction") == 0);
        } else {
            assert(tokens("f() { echo $((1 + 2)); }").count("Left_DollarDParen") == 1);
            assertThrown!ParseError(tokens("f() { echo ok }"));
        }
    }
}

unittest {
    import std.algorithm.searching : count;
    import std.exception : assertThrown;
    auto options = new ShellOptions(true);
    string tokens(string source) {
        return sourceTokenReport(source, options, "[ -c flag ]", false).output;
    }
    assert(tokens(`Package { version = "3.3" }`) == `
    0 Lit_Chars            'Package'
    1 WS_Space             ' '
    2 Lit_LBrace           '{'
    3 WS_Space             ' '
    4 Lit_Chars            'version'
    5 WS_Space             ' '
    6 Arith_Equal          '='
    7 Ignored_Space        ' '
    8 Left_DoubleQuote     '"'
    9 Lit_Chars            '3.3'
   10 Right_DoubleQuote    '"'
   11 Ignored_Space        ' '
   12 Lit_RBrace           '}'
   13 Eof_Real             ''
`[1 .. $]);
    auto dict = tokens("Dict (&d) { a = 42; b = i + 1 }");
    assert(dict.count("Arith_Equal") == 2 && dict.count("Arith_Plus") == 1);
    assert(dict.count("Expr_Name") == 2 && dict.count("Lit_Chars") == 3);
    assert(tokens("haynode parent alice { const age = 50 }").count("KW_Const") == 1);
    foreach (invalid; ["x = 1", "haynode parent alice { age = 50 }",
            "Package { INSTALL { x = 1 } }", "Dict { a = 1; b = }"])
        assertThrown!ParseError(tokens(invalid));
}

unittest {
    auto ysh = new ShellOptions(true);
    auto osh = new ShellOptions();
    auto definition = syntaxTreeText("  function run {\n### Help\n return 3;\n}", ysh);
    assert(definition.indexOf("(ShFunction") == 0);
    assert(definition.indexOf("keyword:<KW_Function function>") >= 0);
    assert(definition.indexOf("name_tok:<Lit_Chars run>") >= 0);
    assert(definition.indexOf(`doc_token:<Ignored_Comment " Help">`) >= 0);
    assert(definition.indexOf(`code_str:"function run {\n### Help\n return 3;\n}"`) >= 0);
    auto redirected = syntaxTreeText("run() { echo ready; } >out", ysh);
    assert(redirected.indexOf("body:(command.Redirect") >= 0);
    assert(redirected.indexOf("code_str:") < 0);
    auto loop = syntaxTreeText(`while (true) { break 2; continue "$level"; }`, ysh);
    assert(loop.indexOf("keyword:<ControlFlow_Break break>") >= 0);
    assert(loop.indexOf("keyword:<ControlFlow_Continue continue>") >= 0);
    assert(loop.indexOf("arg_word:(w (DQ ($ level)))") >= 0);
    assert(syntaxTreeText("exit 3 >out", osh) == syntaxTreeText("exit 3", osh));
    auto rejected = "  >out exit 3";
    import std.exception : collectException;
    auto error = collectException!ParseError(syntaxTreeText(rejected, ysh));
    assert(error !is null && error.msg == "Control flow shouldn't have redirects");
    assert(error.sourceSpan.source == rejected && error.sourceSpan.offset == 7 && error.sourceSpan.length == 4);
}

unittest {
    auto osh = new ShellOptions();
    auto append = syntaxTreeText("value+=part", osh);
    assert(append.indexOf(`left:<Lit_VarLike "value+=">`) >= 0);
    assert(append.indexOf("op:assign_op.PlusEqual") >= 0);
    auto indexed = syntaxTreeText(`value[i+2]="new" >out`, osh);
    assert(indexed.indexOf("lhs:(sh_lhs.IndexedName") >= 0);
    assert(indexed.indexOf("left:<Lit_ArithVarLike i>") >= 0);
    assert(indexed.indexOf("rhs:(w (DQ <Lit_Chars new>))") >= 0);
    auto initializer = syntaxTreeText("value+=(one ~/two $(touch sentinel))", osh);
    assert(initializer.indexOf("(word_part.InitializerLiteral") >= 0);
    assert(initializer.indexOf("(InitializerWord.ArrayWord") >= 0);
    assert(initializer.indexOf("word_part.TildeSub") >= 0);
    assert(initializer.indexOf("(CommandSub") >= 0);
    assert(syntaxTreeText("value=()", osh).indexOf("pairs:[]") >= 0);
}

private final class DependencyScan {
    string[] programs;
    string[] dynamicWords;
    bool[string] shellFunctions;
    private bool[string] observed;

    void addProgram(string name) {
        if (name in observed) return;
        observed[name] = true;
        programs ~= name;
    }
}

// Only the dependency tool installs an observer. Its parser can create nested
// command parsers through the expression, redirection, and word validators.
// Keep the observer scoped to this synchronous parse on the calling thread.
private DependencyScan activeDependencies;

struct CommandDependencies {
    string[] programs;
    string[] dynamicWords;
}

CommandDependencies commandDependencies(string source, ShellOptions options) {
    auto saved = activeDependencies;
    auto scan = new DependencyScan();
    activeDependencies = scan;
    scope (exit) activeDependencies = saved;
    parseProgram(source, ReturnMode.shell, options);
    CommandDependencies result;
    foreach (name; scan.programs) if (name !in scan.shellFunctions) result.programs ~= name;
    result.dynamicWords = scan.dynamicWords;
    return result;
}

void validateDoubleQuoted(string content, ShellOptions options = null, const SpliceSyntax* spliceSyntax = null,
        HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow, bool expression = false) {
    auto parser = new ProgramParser("", true, ReturnMode.shell, false, options, null, false, false,
        spliceSyntax, true, ParameterWordMode.none, false, null, hereDocumentPolicy);
    parser.evaluateDoubleQuoted(content, null, expression ? QuoteContext.expression : QuoteContext.templateText);
}

string[] evaluateShellWords(string source, Memory mem, const SpliceSyntax* spliceSyntax = null) {
    auto parser = new ProgramParser(source, false, ReturnMode.shell, true, mem.options, null, false, false,
        spliceSyntax, true, ParameterWordMode.none, false, null, HereDocumentPolicy.disallow);
    string[] words;
    while (parser.current_.kind != TokenKind.eof) {
        if (parser.current_.kind == TokenKind.newline) { parser.advance(); continue; }
        if (parser.current_.kind == TokenKind.newline) parser.advance();
        else words ~= parser.readCommandWord(mem);
    }
    return words;
}

void validateShellWords(string source, ShellOptions options = null, const SpliceSyntax* spliceSyntax = null,
        SourceTokenTape tape = null) {
    auto parser = new ProgramParser(source, true, ReturnMode.shell, true, options, null, false, false,
        spliceSyntax, true, ParameterWordMode.none, false, null, HereDocumentPolicy.disallow);
    parser.sourceTokenTape_ = tape;
    while (parser.current_.kind != TokenKind.eof) {
        if (parser.current_.kind == TokenKind.newline) { parser.advance(); continue; }
        const start = parser.current_.offset;
        BraceWordPart[] parts;
        size_t end;
        parser.readCommandWord(null, false, WordUse.argument, true, tape is null ? null : &end,
            tape is null ? null : &parts);
        if (tape !is null) tape.word(source[start .. end], parts);
    }
}

/// Read a delimiter with the same quote and escape grammar as any shell
/// word. The isolated word parser cannot register outer here-documents.
package string parseHereDocumentDelimiter(string source, ShellOptions options,
        const SpliceSyntax* spliceSyntax, bool dynamicWord, out size_t end) {
    auto parser = new ProgramParser(source, true, ReturnMode.shell, true, options,
        null, false, false, spliceSyntax);
    auto first = parser.current_;
    BraceWordPart[] parts;
    string[] words;
    try { words = parser.readCommandWord(null, false, WordUse.argument, false, &end, &parts); }
    catch (ParseError error) {
        if (error.msg.endsWith("(OILS-ERR-17)")) {
            // The reference underlines the quoted part when bare text follows it.
            foreach_reverse (part; parts) {
                if (part.token.kind != TokenKind.stringValue && part.token.kind != TokenKind.doubleQuoted) continue;
                error.sourceSpan = SourceErrorSpan(source, part.token.offset, 1);
                break;
            }
        }
        throw error;
    }
    if (dynamicWord) {
        auto error = new ParseError("Invalid here doc delimiter");
        error.locate(source, first.offset, ProgramParser.debugWordLength(source, first));
        throw error;
    }
    return words[0];
}

unittest {
    import std.exception : assertThrown;

    foreach (rejected; [
            "printf leaked; echo >",
            "printf leaked; [[ -n ]]",
            "printf leaked; var x = 1 +",
            "printf leaked; ; echo skipped",
            "printf leaked \\\n; echo >",
            "if\n true\nthen printf leaked\nfi; echo >",
        ]) {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        assertThrown!ParseError(executeProgram("printf 'kept\\n'\n" ~ rejected, mem));
        output.rewind();
        assert(output.readln() == "kept\n" && output.readln().length == 0);
    }
}

unittest {
    import std.exception : collectException;

    foreach (ysh; [false, true]) {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("ysh:all", ysh);
        foreach (delimiter; ["$name", "\"${name}\"", "$(printf END)"]) {
            auto source = "printf leaked; cat <<" ~ delimiter ~ "\nbody\nEND\n";
            auto error = collectException!ParseError(executeProgram(source, mem));
            assert(error !is null && error.msg == "Invalid here doc delimiter");
            assert(error.sourceSpan.source.ptr + error.sourceSpan.offset == source.ptr + 21);
            output.rewind();
            assert(output.readln().length == 0);
        }
        auto source = "printf ready; cat <<'E'ND\n$HOME\nEND\n";
        auto error = collectException!ParseError(executeProgram(source, mem));
        output.rewind();
        if (ysh) {
            assert(error !is null && error.msg.endsWith("(OILS-ERR-17)"));
            assert(error.sourceSpan.source.ptr + error.sourceSpan.offset == source.ptr + 20);
            assert(output.readln().length == 0);
        } else {
            assert(error is null);
            assert(output.readln() == "ready$HOME\n");
        }
    }
}

unittest {
    import std.exception : assertThrown;

    auto output = File.tmpfile();
    auto mem = new Memory(output, File.tmpfile());
    mem.options.set("ysh:all", true);
    executeProgram(`func add(
      x Int, # positional
      y Int = 3
    ) => Int { return (x + y) }
    proc show(
      label Str;
      items List[
        Int
      ]
    ) { for i, item in (items) { echo $label $i $[add(item)] } }
    show value ([4, 5])`, mem);
    output.rewind();
    assert(output.readln() == "value 0 7\n");
    assert(output.readln() == "value 1 8\n");
    assert(!output.readln().length);
    assertThrown!ParseError(parseProgram("func f()\n{ return (1) }", ReturnMode.shell, mem.options));
    assertThrown!ParseError(parseProgram("proc p(x,\n ...rest,\n y) { echo hi }", ReturnMode.shell, mem.options));
}

unittest {
    // Commands such as xargs -I {} need an ordinary argument at this position.
    foreach (strict; [false, true]) {
        auto output = File.tmpfile();
        auto mem = new Memory(output, File.tmpfile());
        mem.options.set("ysh:all", strict);
        executeProgram("echo {} after {}", mem);
        output.rewind();
        assert(output.readln() == "{} after {}\n");
    }
}

unittest {
    // core/state.py keeps script identity separate from the mutable ARGV
    // cell; both quoted and unquoted $0 preserve the complete script name.
    auto output = File.tmpfile();
    auto errors = File.tmpfile();
    auto mem = new Memory(output, errors);
    mem.options.set("parse_at", true);
    mem.initializeArguments("directory/script with spaces.grease", ["one word", "two"]);
    executeProgram("echo $0; echo \"$0\"; write @ARGV", mem);
    output.rewind();
    assert(output.readln() == "directory/script with spaces.grease\n");
    assert(output.readln() == "directory/script with spaces.grease\n");
    assert(output.readln() == "one word\n");
    assert(output.readln() == "two\n");
    assert(output.readln().length == 0);
    executeProgram("call ARGV->append('later')", mem);
    assert(mem.argumentZero == "directory/script with spaces.grease");
    assert(mem.get("ARGV").listValue.length == 3);
}

unittest {
    import yshd.expr : evaluate;
    import yshd.value : repr;

    auto mem = new Memory();
    mem.options.set("parse_brace", true);
    mem.options.set("parse_paren", true);

    executeProgram(
        "var x = 1\n" ~
        "setvar x = 42\n" ~
        "var a, b\n" ~
        "var left, right = 3, 4\n" ~
        "setvar left, right = right, left\n",
        mem);

    assert(repr(mem.get("x")) == "42");
    assert(repr(mem.get("a")) == "null");
    assert(repr(mem.get("b")) == "null");
    assert(repr(mem.get("left")) == "4");
    assert(repr(mem.get("right")) == "3");

    executeProgram(
        "var items = [1, 2, 3]\n" ~
        "setvar items[0], items[1] = items[1], items[0]\n" ~
        "var record = {int: 42}\n" ~
        "setvar items[0], record.int = record.int, items[0]\n",
        mem);

    executeProgram(
        "var captured = 40\n" ~
        "var default_value = 2\n" ~
        "func add(amount, extra = default_value) {\n" ~
        "  var result = captured + amount + extra\n" ~
        "  return (result)\n" ~
        "}\n" ~
        "var answer = add(0)\n" ~
        "setvar default_value = 99\n" ~
        "var explicit_answer = add(1, 3)\n",
        mem);
    assert(repr(mem.get("answer")) == "42");
    assert(repr(mem.get("explicit_answer")) == "44");

    executeProgram(
        "var called = 0\n" ~
        "func store(value) { setglobal called = value; return (null) }\n" ~
        "call store(7)\n",
        mem);
    assert(repr(mem.get("called")) == "7");

    executeProgram(
        "func rest_pick(first, ...rest) { return (rest[1]) }\n" ~
        "var rest_answer = rest_pick(0, 10, 20)\n" ~
        "var positional_values = [1, 2, 3]\n" ~
        "func second(...args) { return (args[1]) }\n" ~
        "var spread_answer = second(...positional_values)\n" ~
        "func named_add(; x = 3, y = 4) { return (x + y) }\n" ~
        "var named_answer = named_add(y = 10)\n" ~
        "func named_rest(; ...other) { return (other.z) }\n" ~
        "var named_values = {z: 9}\n" ~
        "var named_spread_answer = named_rest(; ...named_values)\n",
        mem);
    assert(repr(mem.get("rest_answer")) == "20");
    assert(repr(mem.get("spread_answer")) == "2");
    assert(repr(mem.get("named_answer")) == "13");
    assert(repr(mem.get("named_spread_answer")) == "9");

    executeProgram(
        "var proc_value = ''\n" ~
        "proc capture(first, ...rest) {\n" ~
        "  setglobal proc_value = first ++ ':' ++ rest[1]\n" ~
        "}\n" ~
        "capture alpha beta gamma\n" ~
        "var open_proc_value = ''\n" ~
        "proc open_capture { setglobal open_proc_value = ARGV[1] }\n" ~
        "open_capture red green blue\n",
        mem);
    assert(repr(mem.get("proc_value")) == "\"alpha:gamma\"");
    assert(repr(mem.get("open_proc_value")) == "\"green\"");

    executeProgram(
        "func classify(number) {\n" ~
        "  if (number < 0) {\n" ~
        "    return (-1)\n" ~
        "  } else if (number === 0) {\n" ~
        "    return (0)\n" ~
        "  } else {\n" ~
        "    return (1)\n" ~
        "  }\n" ~
        "}\n" ~
        "var negative = classify(-2)\n" ~
        "var zero = classify(0)\n" ~
        "var positive = classify(3)\n",
        mem);
    assert(repr(mem.get("negative")) == "-1");
    assert(repr(mem.get("zero")) == "0");
    assert(repr(mem.get("positive")) == "1");

    executeProgram(
        "var elif_value = 0\n" ~
        "if (false) { setvar elif_value = 1 } " ~
        "elif (true) { setvar elif_value = 2 } " ~
        "else { setvar elif_value = 3 }\n",
        mem);
    assert(repr(mem.get("elif_value")) == "2");

    executeProgram(
        "func factorial(number) {\n" ~
        "  if (number <= 1) { return (1) }\n" ~
        "  return (number * factorial(number - 1))\n" ~
        "}\n" ~
        "var factorial_of_six = factorial(6)\n",
        mem);
    assert(repr(mem.get("factorial_of_six")) == "720");

    executeProgram(
        "var iteration = 0\n" ~
        "var visits = 0\n" ~
        "while (iteration < 5) {\n" ~
        "  setvar iteration = iteration + 1\n" ~
        "  if (iteration === 2) { continue }\n" ~
        "  if (iteration === 4) { break }\n" ~
        "  setvar visits = visits + 1\n" ~
        "}\n" ~
        "var once = 0\n" ~
        "while true { setvar once = once + 1; break }\n",
        mem);
    assert(repr(mem.get("iteration")) == "4");
    assert(repr(mem.get("visits")) == "2");
    assert(repr(mem.get("once")) == "1");

    executeProgram(
        "var break_visits = 0\n" ~
        "for i in (0 ..< 3) {\n" ~
        "  for j in (0 ..< 3) {\n" ~
        "    setvar break_visits = break_visits + 1\n" ~
        "    if (j === 1) { break 2 }\n" ~
        "  }\n" ~
        "  setvar break_visits = break_visits + 100\n" ~
        "}\n" ~
        "var continue_visits = 0\n" ~
        "for i in (0 ..< 3) {\n" ~
        "  for j in (0 ..< 3) {\n" ~
        "    if (j === 1) { continue 2 }\n" ~
        "    setvar continue_visits = continue_visits + 1\n" ~
        "  }\n" ~
        "  setvar continue_visits = continue_visits + 100\n" ~
        "}\n",
        mem);
    assert(repr(mem.get("break_visits")) == "2");
    assert(repr(mem.get("continue_visits")) == "3");

    executeProgram(
        "var list_total = 0\n" ~
        "for item in ([1, 2, 3]) { setvar list_total = list_total + item }\n" ~
        "var indexed = 0\n" ~
        "for index, item in ([10, 20, 30]) {\n" ~
        "  setvar indexed = indexed + index + item\n" ~
        "}\n" ~
        "var range_total = 0\n" ~
        "for item in (0 ..< 4) { setvar range_total = range_total + item }\n" ~
        "var dict_total = 0\n" ~
        "for index, key, value in ({first: 5, second: 7}) {\n" ~
        "  setvar dict_total = dict_total + index + value\n" ~
        "}\n" ~
        "var loop_skips = 0\n" ~
        "for item in ([1, 2, 3, 4]) {\n" ~
        "  if (item === 2) { continue }\n" ~
        "  if (item === 4) { break }\n" ~
        "  setvar loop_skips = loop_skips + item\n" ~
        "}\n",
        mem);
    assert(repr(mem.get("list_total")) == "6");
    assert(repr(mem.get("indexed")) == "63");
    assert(repr(mem.get("range_total")) == "6");
    assert(repr(mem.get("dict_total")) == "13");
    assert(repr(mem.get("loop_skips")) == "4");

    executeProgram(
        "var word_index_total = 0\n" ~
        "var final_word = ''\n" ~
        "for index, word in red green blue {\n" ~
        "  setvar word_index_total = word_index_total + index\n" ~
        "  setvar final_word = word\n" ~
        "}\n",
        mem);
    assert(repr(mem.get("word_index_total")) == "3");
    assert(repr(mem.get("final_word")) == "\"blue\"");

    bool rejectedNonIterable;
    try {
        executeProgram("for item in (42) { setvar item = 1 }\n", mem);
    } catch (YshError error) {
        rejectedNonIterable = true;
    }
    assert(rejectedNonIterable);

    bool rejectedThreeVariableList;
    try {
        executeProgram("for i, item, extra in ([1, 2]) {}\n", mem);
    } catch (YshError error) {
        rejectedThreeVariableList = true;
    }
    assert(rejectedThreeVariableList);

    bool rejectedBreakOutsideLoop;
    executeProgram("break\n", mem); // OSH defaults warn and return zero.
    assert(mem.lastStatus == 0);
    mem.options.set("strict_control_flow", true);
    try {
        executeProgram("break\n", mem);
    } catch (YshError error) {
        rejectedBreakOutsideLoop = true;
    }
    assert(rejectedBreakOutsideLoop);
    mem.options.set("strict_control_flow", false);

    assert(repr(mem.get("items")) == "[42, 1, 3]");
    assert(repr(evaluate("record.int", mem)) == "2");

    executeProgram("const fixed = 'value'\n", mem);
    bool rejected;
    try {
        executeProgram("setvar fixed = 'changed'\n", mem);
    } catch (YshError error) {
        rejected = true;
    }
    assert(rejected);

    // Comments terminate at the newline in command mode.
    executeProgram("var commented = 9 # note\nsetvar commented = 10\n", mem);
    assert(repr(mem.get("commented")) == "10");
}

unittest {
    auto mem = new Memory();
    // $[dict[...]] is a YSH substitution, not the OSH arithmetic synonym.
    mem.options.set("parse_ysh_expr_sub", true);
    executeProgram(`var key = 'value'; var d = {key: 42}; var quoted = "key=$key $[d["key"]]";`, mem);
    assert(mem.get("quoted").stringValue == "key=value 42");
}

unittest {
    // Grease spec/grease-alias.test.sh: selected unquoted command names
    // expand, unalias removes the definition, missing aliases return status 1.
    auto output = File.tmpfile();
    auto errors = File.tmpfile();
    auto mem = new Memory(output, errors);
    bool stopped;
    try {
        executeProgram(
            "shopt -s ysh:all\n" ~
            "alias ll='echo alias-ok'\n" ~
            "ll\n" ~
            "unalias ll\n" ~
            "alias ll\n", mem);
    } catch (Errexit error) { stopped = error.status == 1; }
    assert(stopped);
    output.rewind();
    assert(output.readln() == "alias-ok\n");
    assert(output.readln().length == 0);
    assert(mem.lastStatus == 1);
    assert(("ll" in mem.aliases) is null);
}

unittest {
    // The source line is parsed before alias definitions on that line are
    // visible. An alias can override a builtin on later lines, but recursion
    // within the replacement is suppressed.
    auto output = File.tmpfile();
    auto errors = File.tmpfile();
    auto mem = new Memory(output, errors);
    executeProgram(
        "alias echo='echo marked'; echo same-line\n" ~
        "echo next-line\n" ~
        "unalias echo\n" ~
        "echo restored\n", mem);
    output.rewind();
    assert(output.readln() == "same-line\n");
    assert(output.readln() == "marked next-line\n");
    assert(output.readln() == "restored\n");
    assert(output.readln().length == 0);
}

unittest {
    // Alias expansion occurs at command position, not in ordinary arguments.
    auto output = File.tmpfile();
    auto errors = File.tmpfile();
    auto mem = new Memory(output, errors);
    executeProgram(
        "alias greet='echo expanded'\n" ~
        "echo greet\n" ~
        "greet literal\n" ~
        "unalias -a\n", mem);
    output.rewind();
    assert(output.readln() == "greet\n");
    assert(output.readln() == "expanded literal\n");
    assert(mem.aliases.length == 0);
}

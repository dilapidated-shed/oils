module yshd.lexer;

import yshd.program : CaptureBoundaries;

import std.format : format;
import std.string : indexOf, lastIndexOf, startsWith;

import yshd.value : YshError;
import yshd.options : ShellOptions, SpliceSyntax;

class LexError : YshError {
    this(string message) {
        super(message, 2);
    }
}

package class ExpressionHereDocumentError : LexError {
    // Keep the original source slice when command and word parsers take
    // their own sub-slices. The interactive reader needs its exact newline.
    private string newline_;

    this(string newline) {
        super(expressionHereDocument);
        newline_ = newline;
    }

    size_t recoveryOffset(string source) const {
        if (newline_.ptr < source.ptr || newline_.ptr + newline_.length > source.ptr + source.length)
            return size_t.max;
        return cast(size_t)(newline_.ptr - source.ptr) + newline_.length;
    }
}

enum TokenKind {
    eof,
    newline,

    integer,
    floating,
    stringValue,
    doubleQuoted,
    backtickSubstitution,
    charValue,
    name,

    nullKeyword,
    trueKeyword,
    falseKeyword,
    andKeyword,
    orKeyword,
    notKeyword,
    inKeyword,
    ifKeyword,
    elifKeyword,
    elseKeyword,

    varKeyword,
    constKeyword,
    setvarKeyword,
    setglobalKeyword,
    funcKeyword,
    procKeyword,
    returnKeyword,
    whileKeyword,
    forKeyword,
    caseKeyword,
    esacKeyword,
    breakKeyword,
    continueKeyword,

    plus,
    minus,
    star,
    slash,
    slashSlash,
    percent,
    starStar,
    plusPlus,
    valuePipe,
    composeThen,
    compose,
    multiply,
    spread,
    namedBind,
    eggexOperator,
    fatArrow,
    thinArrow,
    amp,
    pipe,
    pipeAmp,
    andIf,
    orIf,
    caret,
    tilde,
    shiftLeft,
    shiftRight,
    clobber,
    lessGreater,
    ampGreater,
    ampShiftRight,
    tripleLess,
    ellipsis,
    dotDotLess,
    dotDotEqual,

    less,
    greater,
    processSubIn,
    processSubOut,
    lessEqual,
    greaterEqual,
    tripleEqual,
    notDoubleEqual,
    approximateEqual,
    bang,
    equal,

    leftParen,
    rightParen,
    leftBracket,
    rightBracket,
    leftBrace,
    rightBrace,
    dot,
    colon,
    comma,
    at,
    dollar,
    question,
    semicolon,
    extendedGlobOpen,
    extendedGlobPipe,
    extendedGlobClose,
    parameterSlash,
}

enum ParameterWordMode { none, argument, replacementPattern, nonemptyReplacementPattern }

struct Token {
    TokenKind kind;
    string text;
    size_t offset;
    // In retained shell word mode, [ and ] are literal word bytes.  Keep
    // their spelling for the word evaluator without inventing a nesting
    // boundary in command/operator discovery.
    bool wordBracket;
    // CommandScanner marks the reserved prefix without hiding its pipeline.
    bool timingPrefix;
    // Only a complete shell word can serve as the prefix of a redirect.
    bool startsShellWord;
}

package bool isPipelineOperator(TokenKind kind) {
    return kind == TokenKind.pipe || kind == TokenKind.pipeAmp;
}

package bool isRedirectOperator(TokenKind kind) {
    switch (kind) {
    case TokenKind.greater: case TokenKind.clobber: case TokenKind.shiftRight:
    case TokenKind.less: case TokenKind.lessGreater: case TokenKind.shiftLeft: case TokenKind.tripleLess:
    case TokenKind.ampGreater: case TokenKind.ampShiftRight:
        return true;
    default: return false;
    }
}

struct HereDocument {
    size_t operatorOffset;
    size_t wordEnd;
    size_t bodyStart;
    size_t endOffset;
    string body;
    bool quoted;
    bool stripTabs;
    bool unread;
}

private struct HereDocumentHeader {
    HereDocument document;
    string delimiter;
}

// Interactive lookahead can find a missing body before the parser accepts its
// header. Keep the first missing body's start in the original input.
final class HereDocumentPreview {
    private string input_;
    private size_t missingAfter_ = size_t.max;

    this(string input) { input_ = input; }

    void recordMissing(string source, size_t bodyStart) {
        if (source.ptr < input_.ptr || source.ptr + source.length > input_.ptr + input_.length) return;
        auto start = cast(size_t)(source.ptr - input_.ptr) + bodyStart;
        if (start < missingAfter_) missingAfter_ = start;
    }

    bool missingThrough(size_t end) const { return missingAfter_ <= end; }
    bool missingBefore(size_t end) const { return missingAfter_ < end; }
}

enum missingHereDocument = "Couldn't find terminator for here document";
package enum expressionHereDocument = "Here docs aren't allowed in expressions";
package enum HereDocumentPolicy { allow, disallow, allowAtCaptureEnd }

bool asciiDigit(char c) {
    return c >= '0' && c <= '9';
}

private bool asciiLetter(char c) {
    return (c >= 'a' && c <= 'z') || (c >= 'A' && c <= 'Z');
}

private bool identifierStart(char c) {
    return asciiLetter(c) || c == '_';
}

private bool identifierContinue(char c) {
    return identifierStart(c) || asciiDigit(c);
}

/// word_compile.RemoveLeadingSpaceSQ/DQ tests whole literal tokens. A
/// single whitespace token is content. With multiple tokens either edge
/// can be whitespace even without a newline, for example """ $name """.
package struct TripleQuoteMargins {
    bool skipFirst;
    string indent;

    this(string firstLiteral, string lastLiteral, bool multiple) {
        if (!multiple) return;
        skipFirst = firstLiteral.length != 0;
        foreach (ch; firstLiteral) if (" \t\r\n".indexOf(ch) < 0) { skipFirst = false; break; }
        foreach (ch; lastLiteral) if (ch != ' ' && ch != '\t') return;
        indent = lastLiteral;
    }
}

private bool shellWordBoundary(char c) {
    return " \t\r\n;|&()<>".indexOf(c) >= 0;
}

// A decoded byte alone cannot distinguish a byte literal from a Unicode
// code point. Classify the original spelling after the lexer checks digits.
package bool bracedUnicode(string raw) {
    return raw.startsWith("\\u{") || raw.startsWith("\\U{");
}

package string characterId(string raw, bool eggex = false) {
    if (bracedUnicode(raw)) return "Char_UBraced";
    if (raw.startsWith("\\y")) return "Char_YHex";
    if (eggex && raw.startsWith("\\x")) return "Char_Hex";
    if (raw.length == 2 && raw[0] == '\\' && "\\\"'nrt".indexOf(raw[1]) >= 0)
        return "Char_OneChar";
    return null;
}

/// Shared lexer foundation for the D YSH frontend.
///
/// Expression parsing currently asks it to treat newlines as whitespace.
/// Command parsing asks it to emit newline tokens. This mirrors the fact that
/// the upstream frontend switches lexical/grammar modes rather than having
/// separate unrelated tokenizers.
class Lexer {
    private string input_;
    private size_t position_;
    private bool emitNewlines_;
    private bool recognizeHereDocuments_;
    private ShellOptions options_;
    private ParameterWordMode parameterWordMode_;
    bool expressionStrings;
    bool extendedGlobEnabled;
    // The command parser enables this only for the ... and/or production.
    // Source bytes and offsets stay intact; only emitted newline tokens change.
    bool multiline;
    private size_t newlineState_;
    private size_t newlineErrorOffset_;
    private bool commandStart_ = true;
    private bool expressionCommand_;
    private bool bracketArguments_;
    private bool declarationHeader_;
    private bool typedDeclaration_;
    private size_t expressionDepth_;
    private struct Boundary {
        TokenKind close;
        bool parameter;
        bool expression;
        bool conditional;
        bool multiline;
        bool extendedGlob;
        bool shellCommands;
        bool expressionPreview;
        bool shellArray;
        size_t extendedGlobOffset;
    }
    private Boundary[] boundaries_;
    private Token previousToken_;
    private HereDocument[] pendingDocuments_;
    private HereDocumentHeader[] documentHeaders_;
    private size_t priorDocumentEnd_;
    private HereDocumentPreview documentPreview_;
    private HereDocumentPolicy hereDocumentPolicy_;
    HereDocument[size_t] hereDocuments;
    // A reader looking only for a command's closing token can consume its
    // here-documents at the newline, after reading any nested commands.
    package bool readHereDocumentsAtNewline;
    package CaptureBoundaries captureBoundaries;
    package size_t captureReadEnd;
    // Start of a still-open substitution while scanning a quoted word.
    package size_t unfinishedSubstitution = size_t.max;
    package bool retainedCasePattern;

    package void enterShellArrayLiteral() {
        assert(boundaries_.length && boundaries_[$ - 1].close == TokenKind.rightParen);
        boundaries_[$ - 1].shellArray = true;
    }

    this(string input, bool emitNewlines = false, size_t startOffset = 0, bool recognizeHereDocuments = true,
            ShellOptions options = null, HereDocument[] inheritedDocuments = [], size_t priorDocumentEnd = 0,
            bool extendedGlobEnabled = true, ParameterWordMode parameterWordMode = ParameterWordMode.none,
            HereDocumentPreview documentPreview = null,
            HereDocumentPolicy hereDocumentPolicy = HereDocumentPolicy.allow) {
        input_ = input;
        emitNewlines_ = emitNewlines;
        recognizeHereDocuments_ = recognizeHereDocuments;
        options_ = options;
        parameterWordMode_ = parameterWordMode;
        documentPreview_ = documentPreview;
        hereDocumentPolicy_ = hereDocumentPolicy;
        this.extendedGlobEnabled = extendedGlobEnabled;
        expressionStrings = !emitNewlines;
        assert(startOffset <= input.length);
        position_ = startOffset;
        pendingDocuments_ = inheritedDocuments.dup;
        priorDocumentEnd_ = priorDocumentEnd;
        foreach (document; inheritedDocuments) hereDocuments[document.operatorOffset] = document;
    }

    @property size_t offset() const { return position_; }
    @property size_t priorDocumentEnd() const { return priorDocumentEnd_; }

    /// A completion proposal, never part of the parsed input. Only the
    /// editor uses it, and verifies the entire proposal with parseProgram.
    package string pendingClosers() const {
        string result;
        foreach_reverse (boundary; boundaries_) {
            switch (boundary.close) {
            case TokenKind.rightParen: result ~= ")"; break;
            case TokenKind.rightBracket: result ~= "]"; break;
            case TokenKind.rightBrace: result ~= "}"; break;
            default: return null;
            }
        }
        return result;
    }
    @property size_t newlineErrorOffset() const { return newlineErrorOffset_; }

    // Conditional delimiters use a fresh lexical context on either side.
    // Here-document input still belongs to the enclosing logical line.
    package Lexer restartAtConditionalBoundary(size_t offset, bool recognizeHereDocuments = true) {
        auto replacement = new Lexer(input_, emitNewlines_, offset, recognizeHereDocuments, options_,
            [], priorDocumentEnd_, extendedGlobEnabled, parameterWordMode_, documentPreview_, hereDocumentPolicy_);
        replacement.multiline = multiline;
        replacement.pendingDocuments_ = pendingDocuments_;
        replacement.documentHeaders_ = documentHeaders_;
        replacement.hereDocuments = hereDocuments;
        replacement.readHereDocumentsAtNewline = readHereDocumentsAtNewline;
        replacement.captureBoundaries = captureBoundaries;
        replacement.captureReadEnd = captureReadEnd;
        return replacement;
    }

    // In a conditional comparison, the '=' of '<=' or '>=' begins the operand.
    package void rereadConditionalEquals() {
        assert(previousToken_.kind == TokenKind.lessEqual || previousToken_.kind == TokenKind.greaterEqual);
        assert(position_ == previousToken_.offset + 2);
        --position_;
    }

    // The case parser has disambiguated an opening parenthesis. At the
    // beginning of a command the lexer alone would assume a subshell.
    package void beginCasePattern() {
        assert(boundaries_.length && boundaries_[$ - 1].close == TokenKind.rightParen);
        boundaries_[$ - 1].expression = true;
        boundaries_[$ - 1].shellCommands = false;
    }

    @property bool expressionMode() const {
        return !emitNewlines_ || expressionCommand_ || (boundaries_.length && boundaries_[$ - 1].expression);
    }

    @property bool previewsExpressionCapture() const {
        return documentPreview_ !is null &&
            (expressionMode || (boundaries_.length && boundaries_[$ - 1].expressionPreview));
    }

    // Interactive lookahead needs to detect rejected here-document headers
    // before the caller reads another line, without changing lexical tokens.
    void previewExpressionDelimiter(bool outermost = false) {
        if (documentPreview_ !is null && boundaries_.length && (!outermost || boundaries_.length == 1))
            boundaries_[$ - 1].expressionPreview = true;
    }

    package void previewParameterCapture(size_t start, bool quoted, const SpliceSyntax* spliceSyntax = null) {
        if (documentPreview_ is null || (hereDocumentPolicy_ != HereDocumentPolicy.disallow && !previewsExpressionCapture))
            return;
        import yshd.program : previewIncompleteParameter;
        previewIncompleteParameter(input_[start .. $], quoted, options_, spliceSyntax, documentPreview_);
    }

    package size_t bracedParameterClose(size_t openOffset, bool quoted, const SpliceSyntax* spliceSyntax = null) {
        import yshd.program : parameterExpansionClose;
        if (captureBoundaries !is null) captureReadEnd = input_.length;
        const policy = expressionMode || previewsExpressionCapture
            ? HereDocumentPolicy.disallow : hereDocumentPolicy_;
        return parameterExpansionClose(input_, openOffset, quoted, options_, spliceSyntax, policy,
            documentPreview_, captureBoundaries, &newlineErrorOffset_);
    }

    @property bool inExtendedGlobArm() const {
        return boundaries_.length != 0 && boundaries_[$ - 1].extendedGlob;
    }

    @property bool atParameterWordTopLevel() const {
        return parameterWordMode_ != ParameterWordMode.none && !boundaries_.length;
    }

    // A leading @ is ambiguous until the command parser has committed to
    // the current logical line's parse_at option. Let it resolve the @
    // that was already read by lookahead when the preceding line finished.
    @property bool canOpenLeadingAtExtendedGlob() const {
        return (inExtendedGlobArm || atParameterWordTopLevel || extendedGlobWordMode()) &&
            previousToken_.kind == TokenKind.at && previousToken_.offset + 1 == position_ && startsWith("(");
    }

    Token openLeadingAtExtendedGlob() {
        assert(canOpenLeadingAtExtendedGlob);
        auto start = previousToken_.offset;
        ++position_;
        return enterExtendedGlob(Token(TokenKind.extendedGlobOpen, input_[start .. position_], start));
    }

    // The scalar parser already knows the end of this substitution. Preserve
    // the containing lexical mode and any already queued here documents.
    void skipScalarExpansion(size_t endOffset) {
        assert(position_ <= endOffset && endOffset <= input_.length);
        position_ = endOffset;
    }

    private bool tripleQuoteAllowed() const {
        if (!emitNewlines_) return true;
        if (options_ !is null && !options_.get("parse_triple_quote")) return false;
        if (expressionCommand_ || expressionDepth_ || position_ == 0) return true;
        auto previous = input_[position_ - 1];
        return previous == ' ' || previous == '\t' || previous == '\n' || previous == ';' ||
            previous == '(' || previous == '<' || previous == '>' || previous == '$';
    }

    Token peek(const SpliceSyntax* spliceSyntax = null) {
        if (captureBoundaries !is null) captureReadEnd = input_.length;
        auto saved = position_;
        auto savedStart = commandStart_;
        auto savedExpression = expressionCommand_;
        auto savedBracketArguments = bracketArguments_;
        auto savedDeclarationHeader = declarationHeader_;
        auto savedTypedDeclaration = typedDeclaration_;
        auto savedDepth = expressionDepth_;
        auto savedBoundaries = boundaries_.dup;
        auto savedPrevious = previousToken_;
        auto savedPending = pendingDocuments_.dup;
        auto savedHeaders = documentHeaders_;
        auto savedPriorDocumentEnd = priorDocumentEnd_;
        auto savedDocuments = hereDocuments.dup;
        auto savedNewlineState = newlineState_;
        scope (exit) {
            position_ = saved;
            commandStart_ = savedStart;
            expressionCommand_ = savedExpression;
            bracketArguments_ = savedBracketArguments;
            declarationHeader_ = savedDeclarationHeader;
            typedDeclaration_ = savedTypedDeclaration;
            expressionDepth_ = savedDepth;
            boundaries_ = savedBoundaries;
            previousToken_ = savedPrevious;
            pendingDocuments_ = savedPending;
            documentHeaders_ = savedHeaders;
            priorDocumentEnd_ = savedPriorDocumentEnd;
            hereDocuments = savedDocuments;
            newlineState_ = savedNewlineState;
        }
        return next(spliceSyntax);
    }

    Token next(const SpliceSyntax* spliceSyntax = null) {
        newlineErrorOffset_ = 0;
        while (true) {
            auto token = nextRaw(spliceSyntax);
            if (token.kind == TokenKind.newline) {
                ++newlineState_;
                if (multilineActive()) {
                    if (newlineState_ > 1) {
                        newlineErrorOffset_ = token.offset + 1;
                        throw new LexError("Invalid blank line in multiline mode");
                    }
                    continue;
                }
            } else newlineState_ = 0;
            return token;
        }
    }

    private bool multilineActive() const {
        return boundaries_.length ? boundaries_[$ - 1].multiline : multiline;
    }

    private bool braceInWord(size_t offset) const {
        // Keep the grammar's compact empty block, e.g. `proc p () {}`.
        auto groupStart = input_[offset] == '{' ? offset : offset ? offset - 1 : 0;
        auto groupEnd = groupStart + 2;
        if (groupEnd <= input_.length && input_[groupStart .. groupEnd] == "{}" &&
                (!groupStart || shellWordBoundary(input_[groupStart - 1])) &&
                (groupEnd == input_.length || shellWordBoundary(input_[groupEnd]))) return false;
        auto before = offset;
        while (before >= 2 && input_[before - 2 .. before] == "\\\n") before -= 2;
        if (before && !shellWordBoundary(input_[before - 1])) return true;
        // A delimiter escaped in the previous word part does not end it.
        auto backslashes = before ? before - 1 : 0;
        while (backslashes && input_[backslashes - 1] == '\\') --backslashes;
        if (before && (before - 1 - backslashes) % 2) return true;
        auto after = offset + 1;
        while (after + 1 < input_.length && input_[after .. after + 2] == "\\\n") after += 2;
        return after < input_.length && !shellWordBoundary(input_[after]);
    }

    private Token enterExtendedGlob(Token opener) {
        auto boundary = Boundary(TokenKind.extendedGlobClose, false, false, false, false, true);
        boundary.extendedGlobOffset = opener.offset;
        boundaries_ ~= boundary;
        previousToken_ = opener;
        commandStart_ = false;
        return opener;
    }

    private Token nextRaw(const SpliceSyntax* spliceSyntax) {
        bool insideExtendedGlob = inExtendedGlobArm;
        auto token = nextToken();
        if (captureBoundaries !is null &&
                (token.kind == TokenKind.leftBrace || token.kind == TokenKind.rightBrace))
            captureReadEnd = input_.length;
        if (token.kind == TokenKind.extendedGlobOpen) return enterExtendedGlob(token);
        auto boundary = boundaries_.length ? boundaries_[$ - 1]
            : Boundary(TokenKind.eof, false, !emitNewlines_ || expressionCommand_, false, multiline);
        bool substitution = previousToken_.kind == TokenKind.dollar && previousToken_.offset + 1 == token.offset;
        bool splitSubstitution = previousToken_.kind == TokenKind.at && previousToken_.offset + 1 == token.offset &&
            token.kind == TokenKind.leftParen;
        bool opensSubstitution = (substitution || splitSubstitution) &&
            (token.kind == TokenKind.leftParen || token.kind == TokenKind.leftBrace || token.kind == TokenKind.leftBracket);
        if ((insideExtendedGlob || atParameterWordTopLevel) && !opensSubstitution) {
            if (token.kind == TokenKind.extendedGlobClose) --boundaries_.length;
            previousToken_ = token;
            return token;
        }
        bool conditional = boundary.conditional || (commandStart_ && token.kind == TokenKind.leftBracket &&
            token.offset + 1 < input_.length && input_[token.offset + 1] == '[');
        bool declarationBody = declarationHeader_ && !expressionDepth_ && token.kind == TokenKind.leftBrace;
        // Without parse_brace, an isolated opening brace in argument
        // position can be an ordinary word. Preserve command groups and
        // function headers, and leave possible block bodies to the parser.
        if (token.kind == TokenKind.leftBrace && options_ !is null && !options_.get("parse_brace") &&
                !commandStart_ && !declarationBody && previousToken_.kind != TokenKind.rightParen &&
                !substitution && !boundary.parameter && !expressionDepth_ && shellWordMode()) {
            auto end = token.offset + 1;
            while (end < input_.length && " \t\r\n".indexOf(input_[end]) >= 0) ++end;
            if (end == input_.length || ";|&".indexOf(input_[end]) >= 0) token.kind = TokenKind.name;
        }
        // A separately parsed shell-function body no longer includes its
        // outer braces. Only an unmatched argument brace is literal here.
        if (token.kind == TokenKind.rightBrace && !commandStart_ && !boundaries_.length &&
                !expressionDepth_ && shellWordMode() && options_ !is null && !options_.get("parse_brace"))
            token.kind = TokenKind.name;
        if ((token.kind == TokenKind.leftBrace || token.kind == TokenKind.rightBrace) &&
                !boundary.expression && !boundary.parameter && !substitution &&
                (retainedCasePattern || (emitNewlines_ && !expressionCommand_ &&
                    (!expressionDepth_ || boundary.shellArray) &&
                    !declarationBody && braceInWord(token.offset)))) token.kind = TokenKind.name;
        // A closing ] has no special meaning in a command word unless
        // an argument list or expression actually opened a bracket.
        const ordinaryBrackets = options_ !is null && !options_.get("parse_bracket");
        token.wordBracket = emitNewlines_ && !expressionCommand_ && !bracketArguments_ &&
            !boundary.expression && !substitution && !conditional &&
            ((token.kind == TokenKind.leftBracket && ordinaryBrackets) ||
             (token.kind == TokenKind.rightBracket && (ordinaryBrackets || boundary.close != TokenKind.rightBracket)));
        if (!token.wordBracket && (token.kind == TokenKind.leftBrace || token.kind == TokenKind.leftBracket || token.kind == TokenKind.leftParen)) {
            auto close = token.kind == TokenKind.leftBrace ? TokenKind.rightBrace
                : token.kind == TokenKind.leftBracket ? TokenKind.rightBracket : TokenKind.rightParen;
            if (opensSubstitution) {
                boundary.parameter = token.kind == TokenKind.leftBrace;
                boundary.expression = token.kind == TokenKind.leftBracket;
                boundary.expressionPreview = boundary.expression;
            }
            // A substitution has a fresh word parser in Oils. Likewise typed
            // expressions own their newlines rather than inheriting ... mode.
            bool nestedMultiline = boundary.multiline;
            if (opensSubstitution || expressionCommand_ || boundary.expression ||
                    (token.kind == TokenKind.leftParen && !commandStart_) ||
                    (token.kind == TokenKind.leftBracket && !conditional)) nestedMultiline = false;
            bool shellCommands = token.kind == TokenKind.leftParen &&
                (opensSubstitution || (commandStart_ && !boundary.expression));
            shellCommands |= token.kind == TokenKind.leftBrace && !boundary.parameter && !boundary.expression;
            boundaries_ ~= Boundary(close, boundary.parameter, boundary.expression, conditional, nestedMultiline,
                false, shellCommands, boundary.expressionPreview);
        } else if (!token.wordBracket && boundaries_.length && token.kind == boundaries_[$ - 1].close) --boundaries_.length;
        previousToken_ = token;
        if (!emitNewlines_) return token;
        if (commandStart_) {
            declarationHeader_ = token.kind == TokenKind.procKeyword || token.kind == TokenKind.funcKeyword;
            typedDeclaration_ = token.kind == TokenKind.name && token.text == "typed";
            expressionCommand_ = token.kind == TokenKind.varKeyword || token.kind == TokenKind.constKeyword ||
                token.kind == TokenKind.setvarKeyword || token.kind == TokenKind.setglobalKeyword ||
                token.kind == TokenKind.equal || (token.kind == TokenKind.name && token.text == "call");
            bracketArguments_ = token.kind == TokenKind.name && token.text == "assert";
            commandStart_ = false;
        } else if (typedDeclaration_) {
            declarationHeader_ = token.kind == TokenKind.procKeyword;
            typedDeclaration_ = false;
        }
        if (declarationBody) declarationHeader_ = false;
        if (recognizeHereDocuments_ && token.kind == TokenKind.shiftLeft && !expressionCommand_ && expressionDepth_ == 0)
            registerHereDocument(token.offset, spliceSyntax);
        if (token.kind == TokenKind.leftParen || (token.kind == TokenKind.leftBracket && !token.wordBracket) ||
                (expressionCommand_ && token.kind == TokenKind.leftBrace)) ++expressionDepth_;
        else if (token.kind == TokenKind.rightParen || (token.kind == TokenKind.rightBracket && !token.wordBracket) ||
                (expressionCommand_ && token.kind == TokenKind.rightBrace)) {
            if (expressionDepth_) --expressionDepth_;
        } else if (!expressionCommand_ && !expressionDepth_ && token.kind == TokenKind.leftBrace) commandStart_ = true;
        if (token.kind == TokenKind.newline) {
            foreach (header; documentHeaders_) {
                const start = pendingDocuments_.length ? pendingDocuments_[$ - 1].endOffset : position_;
                readHereDocument(header.document, header.delimiter, start);
            }
            documentHeaders_ = null;
            if (pendingDocuments_.length) {
                foreach (document; pendingDocuments_) if (document.unread) {
                    if (hereDocumentPolicy_ == HereDocumentPolicy.allowAtCaptureEnd && documentPreview_ !is null) {
                        documentPreview_.recordMissing(input_, document.bodyStart);
                        continue;
                    }
                    newlineErrorOffset_ = token.offset + 1;
                    if (hereDocumentPolicy_ == HereDocumentPolicy.disallow)
                        throw new ExpressionHereDocumentError(input_[token.offset .. newlineErrorOffset_]);
                    throw new LexError(missingHereDocument);
                }
                position_ = pendingDocuments_[$ - 1].endOffset;
                pendingDocuments_.length = 0;
            } else if (priorDocumentEnd_ > position_) position_ = priorDocumentEnd_;
            priorDocumentEnd_ = 0;
            if (!multilineActive() && !expressionDepth_) { commandStart_ = true; expressionCommand_ = false; }
        } else if (!expressionDepth_ && (token.kind == TokenKind.semicolon || token.kind == TokenKind.amp ||
                (!expressionCommand_ && (isPipelineOperator(token.kind) || token.kind == TokenKind.andIf || token.kind == TokenKind.orIf)))) {
            commandStart_ = true;
            expressionCommand_ = false;
        }
        return token;
    }

    private size_t hereDocumentBodyStart(size_t wordEnd, const SpliceSyntax* spliceSyntax) {
        if (wordEnd == input_.length) return wordEnd;
        if (input_[wordEnd] == '\n') return wordEnd + 1;
        if (hereDocumentPolicy_ != HereDocumentPolicy.disallow) {
            // Find a command newline without draining the redirect queue.
            // The actual scanner reports syntax errors at their original token.
            auto header = new Lexer(input_, true, wordEnd, false, options_, [], 0,
                extendedGlobEnabled, parameterWordMode_, null, hereDocumentPolicy_);
            header.commandStart_ = false;
            header.boundaries_ = boundaries_.dup;
            header.multiline = multiline;
            header.expressionStrings = expressionStrings;
            header.captureBoundaries = captureBoundaries;
            const syntax = spliceSyntax !is null ? *spliceSyntax
                : options_ is null ? SpliceSyntax.init : options_.spliceSyntax();
            bool atomExpected = true;
            import yshd.arith : shellArithmeticEnd;
            import yshd.program : commandFragmentClose, commandFragmentKind, CommandFragmentKind,
                expressionExpectsAtomAfter;
            try {
                while (true) {
                    auto token = header.nextRaw(&syntax);
                    if (token.kind == TokenKind.newline) return token.offset + 1;
                    if (token.kind == TokenKind.eof) return input_.length;
                    // The child reader owns its newlines and any documents
                    // introduced inside the substitution.
                    auto fragment = commandFragmentKind(header, token, input_, syntax, atomExpected);
                    if (token.kind == TokenKind.dollar && header.startsWith("{")) {
                        auto close = header.bracedParameterClose(token.offset + 1, false, &syntax);
                        header.skipScalarExpansion(close + 1);
                        atomExpected = false;
                    } else if (fragment == CommandFragmentKind.arithmetic) {
                        header.skipScalarExpansion(shellArithmeticEnd(input_, token.offset + 1));
                        atomExpected = false;
                    } else if (fragment == CommandFragmentKind.shell || fragment == CommandFragmentKind.expression) {
                        auto policy = fragment == CommandFragmentKind.expression
                            ? HereDocumentPolicy.disallow : hereDocumentPolicy_;
                        auto close = commandFragmentClose(input_, token.offset + 2, options_, &syntax,
                            null, null, 0, policy, captureBoundaries);
                        header.skipScalarExpansion(close + 1);
                        atomExpected = false;
                    } else atomExpected = expressionExpectsAtomAfter(token.kind);
                }
            } catch (YshError) {
                // The main scan still needs to see an incomplete or invalid
                // header, including when interactive input can continue.
            }
        }
        auto end = wordEnd;
        while (end < input_.length && input_[end] != '\n') ++end;
        return end + (end < input_.length);
    }

    /// Delimiters undergo quote removal, never variable or command expansion.
    /// Bodies remain source data and are skipped by command tokenization.
    private void registerHereDocument(size_t offset, const SpliceSyntax* spliceSyntax) {
        HereDocument document;
        document.operatorOffset = offset;
        auto cursor = position_;
        if (cursor < input_.length && input_[cursor] == '-') { document.stripTabs = true; ++cursor; }
        auto wordStart = cursor;
        string delimiter;
        bool sawWord;
        bool inspectWord, dynamicWord;
        char quote = 0;
        while (cursor < input_.length) {
            auto ch = input_[cursor];
            // An escaped newline disappears before delimiter quote removal.
            // By itself it neither starts a word nor quotes the document.
            if (ch == '\\' && quote != '\'' && cursor + 1 < input_.length &&
                    input_[cursor + 1] == '\n') {
                cursor += 2;
                continue;
            }
            if (!sawWord && (ch == ' ' || ch == '\t')) {
                ++cursor;
                continue;
            }
            if (!sawWord && ch == '#') break; // A comment cannot supply the delimiter word.
            if (!quote && (ch == ' ' || ch == '\t' || ch == '\n' || ch == ';' ||
                    ch == '|' || ch == '&' || ch == '<' || ch == '>')) break;
            if (!sawWord) wordStart = cursor;
            sawWord = true;
            if (quote != '\'' && ch == '$') {
                inspectWord = true;
                if (cursor + 1 < input_.length) {
                    const next = input_[cursor + 1];
                    dynamicWord = dynamicWord || identifierStart(next) ||
                        "0123456789?!@#$*-{([".indexOf(next) >= 0;
                }
            } else if (quote != '\'' && ch == '`') {
                inspectWord = dynamicWord = true;
            }
            ++cursor;
            if (ch == quote && quote) { quote = 0; document.quoted = true; }
            else if (!quote && (ch == '\'' || ch == '"')) { quote = ch; document.quoted = true; }
            else if (ch == '\\' && quote != '\'') {
                if (cursor == input_.length) {
                    position_ = cursor;
                    throw new LexError("unfinished here document delimiter");
                }
                document.quoted = true;
                auto escaped = input_[cursor++];
                if (quote == '"' && escaped != '$' && escaped != '`' && escaped != '\\' && escaped != '"') delimiter ~= '\\';
                delimiter ~= escaped;
            } else delimiter ~= ch;
        }
        if (!sawWord || quote) {
            position_ = cursor;
            throw new LexError("invalid here document delimiter");
        }
        if (inspectWord || document.quoted) {
            import yshd.program : parseHereDocumentDelimiter;
            size_t wordEnd;
            delimiter = parseHereDocumentDelimiter(input_[wordStart .. $], options_, spliceSyntax, dynamicWord, wordEnd);
            cursor = wordStart + wordEnd;
        }
        document.wordEnd = cursor;
        if (captureBoundaries !is null) {
            // The raw delimiter word can extend beyond an apparent ')'.
            if (!readHereDocumentsAtNewline) captureReadEnd = input_.length;
            else {
                auto inspected = cursor + (cursor < input_.length);
                if (inspected > captureReadEnd) captureReadEnd = inspected;
            }
        }
        if (readHereDocumentsAtNewline) {
            documentHeaders_ ~= HereDocumentHeader(document, delimiter);
            return;
        }
        cursor = pendingDocuments_.length ? pendingDocuments_[$ - 1].endOffset : hereDocumentBodyStart(cursor, spliceSyntax);
        readHereDocument(document, delimiter, cursor);
    }

    private void readHereDocument(HereDocument document, string delimiter, size_t cursor) {
        if (priorDocumentEnd_ > cursor) cursor = priorDocumentEnd_;
        document.bodyStart = cursor;
        while (hereDocumentPolicy_ != HereDocumentPolicy.disallow && cursor < input_.length) {
            auto begin = cursor;
            while (cursor < input_.length && input_[cursor] != '\n') ++cursor;
            auto end = cursor;
            if (document.stripTabs) while (begin < end && input_[begin] == '\t') ++begin;
            if (cursor < input_.length) ++cursor;
            // Match native Grease's delimiter comparison after rstrip.
            // Non-terminator lines retain their trailing bytes in the body.
            while (begin < end && " \t\r".indexOf(input_[end - 1]) >= 0) --end;
            if (input_[begin .. end] == delimiter) {
                document.endOffset = cursor;
                pendingDocuments_ ~= document;
                hereDocuments[document.operatorOffset] = document;
                return;
            }
            document.body ~= input_[begin .. cursor];
        }
        if (hereDocumentPolicy_ != HereDocumentPolicy.allow) {
            // A capture can close before a logical newline requests the body.
            // Keep an empty redirect at that boundary, but fail an actual read
            // when the reader is restricted or the body terminator is missing.
            document.unread = true;
        } else if (documentPreview_ is null) {
            position_ = cursor;
            throw new LexError(missingHereDocument);
        } else {
            // Interactive lookahead retains an incomplete header's shape.
            documentPreview_.recordMissing(input_, document.bodyStart);
        }
        document.endOffset = document.bodyStart;
        document.body = null;
        pendingDocuments_ ~= document;
        hereDocuments[document.operatorOffset] = document;
    }

    private bool extendedGlobWordMode() const {
        return extendedGlobEnabled && shellWordMode();
    }

    private bool shellWordMode() const {
        if (!emitNewlines_) return false;
        if (!boundaries_.length) return !expressionCommand_;
        const boundary = boundaries_[$ - 1];
        return !boundary.expression && (boundary.conditional || boundary.shellCommands);
    }

    // An invisible code point after an operator can turn the next command
    // into data, or name a different path. Never remove it from user text.
    // Quoted data and escaped path stars do not take this operator path.
    package static void checkKeySuffix(string input_, size_t end) {
        if (end + 3 > input_.length || cast(ubyte)input_[end] < 0x80) return;
        string code;
        switch (input_[end .. end + 3]) {
        case "\uFE0E": code = "U+FE0E"; break;
        case "\uFE0F": code = "U+FE0F"; break;
        case "\u200B": code = "U+200B"; break;
        case "\u200D": code = "U+200D"; break;
        default: return;
        }
        auto error = new LexError("Invisible " ~ code ~ " after an operator. Remove it or quote the literal text.");
        error.locate(input_, end, 3);
        error.sourceSpan.showByteColumn = true;
        throw error;
    }

    private bool beginsExtendedGlob() const {
        if (position_ + 1 >= input_.length || input_[position_ + 1] != '(' ||
                ",@*+?!".indexOf(input_[position_]) < 0) return false;
        if (input_[position_] == ',') {
            // In these lexical modes a longer literal wins over the opener.
            const after = position_ + 2;
            if (after < input_.length) {
                if (inExtendedGlobArm) return extendedGlobLiteralStop(input_[after]);
                if (atParameterWordTopLevel) return parameterLiteralStop(input_[after]);
            }
        }
        if (input_[position_] != '@') return true;
        // `$@` is a scalar-word fragment followed by a parenthesis.
        if (previousToken_.kind == TokenKind.dollar && previousToken_.offset + 1 == position_) return false;
        if (inExtendedGlobArm)
            return previousToken_.kind != TokenKind.extendedGlobOpen &&
                previousToken_.kind != TokenKind.extendedGlobPipe;
        if (atParameterWordTopLevel) return previousToken_.kind != TokenKind.eof;
        size_t before = position_;
        while (before >= 2 && input_[before - 2 .. before] == "\\\n") before -= 2;
        if (!before) return false;
        const lastByte = input_[before - 1];
        return !shellWordBoundary(lastByte) || (lastByte == ')' &&
            (previousToken_.kind == TokenKind.extendedGlobClose || previousToken_.kind == TokenKind.rightParen));
    }

    private Token nextToken() {
        if (inExtendedGlobArm || atParameterWordTopLevel) return nextPatternWordToken();
        const separated = skipTrivia();
        if (extendedGlobWordMode() && beginsExtendedGlob()) return readExtendedGlobOpen();
        auto token = nextPlainToken();
        if ((token.kind == TokenKind.integer || token.kind == TokenKind.leftBrace) && shellWordMode()) {
            auto previous = previousToken_.kind;
            token.startsShellWord = separated || previous == TokenKind.eof || previous == TokenKind.newline ||
                previous == TokenKind.semicolon || previous == TokenKind.amp || isPipelineOperator(previous) ||
                previous == TokenKind.andIf || previous == TokenKind.orIf ||
                previous == TokenKind.leftParen || previous == TokenKind.rightParen ||
                previous == TokenKind.leftBrace || previous == TokenKind.rightBrace ||
                isRedirectOperator(previous);
        }
        return token;
    }

    private Token readExtendedGlobOpen() {
        auto start = position_;
        position_ += 2;
        return Token(TokenKind.extendedGlobOpen, input_[start .. position_], start);
    }

    private bool beginsProcessSubstitution() const {
        return startsWith("<(") || startsWith(">(");
    }

    private Token readProcessSubstitutionOpen() {
        auto start = position_;
        position_ += 2;
        auto kind = input_[start] == '<' ? TokenKind.processSubIn : TokenKind.processSubOut;
        return Token(kind, input_[start .. position_], start);
    }

    private static bool parameterLiteralStop(char ch) {
        return "$`~/}\"'\0\\#%<>@!?+*".indexOf(ch) >= 0;
    }

    private static bool extendedGlobLiteralStop(char ch) {
        return "\\$`|\"')@*+!?\0".indexOf(ch) >= 0;
    }

    private LexError unfinishedExtendedGlob() {
        auto error = new LexError("Unexpected EOF reading extended glob that began here");
        error.locate(input_, boundaries_[$ - 1].extendedGlobOffset, 2);
        return error;
    }

    private Token nextPatternWordToken() {
        // These words preserve spaces and shell operators as pattern bytes.
        // Only an arm uses | and ) as delimiters. A replacement's pattern
        // additionally ends at the first outer, unquoted slash.
        bool arm = inExtendedGlobArm;
        while (startsWith("\\\n")) position_ += 2;
        auto start = position_;
        if (start == input_.length) {
            if (arm) throw unfinishedExtendedGlob();
            return Token(TokenKind.eof, "", start);
        }
        auto ch = input_[start];
        if (!arm && beginsProcessSubstitution()) return readProcessSubstitutionOpen();
        if (beginsExtendedGlob()) return readExtendedGlobOpen();
        if (previousToken_.offset + 1 == start &&
                ((previousToken_.kind == TokenKind.dollar && "{[(".indexOf(ch) >= 0) ||
                 (previousToken_.kind == TokenKind.at && ch == '('))) return nextPlainToken();
        if (arm && (ch == '|' || ch == ')')) {
            ++position_;
            return Token(ch == '|' ? TokenKind.extendedGlobPipe : TokenKind.extendedGlobClose,
                input_[start .. position_], start);
        }
        if (!arm && ch == '/' && (parameterWordMode_ == ParameterWordMode.replacementPattern ||
                (parameterWordMode_ == ParameterWordMode.nonemptyReplacementPattern &&
                    previousToken_.kind != TokenKind.eof))) {
            ++position_;
            return Token(TokenKind.parameterSlash, "/", start);
        }
        if (ch == '\\') {
            if (start + 1 == input_.length) {
                if (arm) throw unfinishedExtendedGlob();
                throw new LexError("Unexpected EOF reading extended glob escape");
            }
            return shellEscapeToken();
        }
        if (ch == '$') {
            if (!arm && options_ !is null && options_.get("no_parse_dollar")) return nextPlainToken();
            if (start + 1 < input_.length) {
                const next = input_[start + 1];
                if (identifierStart(next) || asciiDigit(next) ||
                        "!?@#$*-{[(\"'".indexOf(next) >= 0) return nextPlainToken();
            }
        }
        if (ch == '\'' || ch == '"' || ch == '`') return nextPlainToken();
        if (ch == '@' && startsWith("@("))
            return nextPlainToken();
        ++position_;
        if (arm) {
            if (!extendedGlobLiteralStop(ch)) {
                while (position_ < input_.length && input_[position_ - 1] != '\n' &&
                        !extendedGlobLiteralStop(input_[position_])) ++position_;
            }
        } else {
            while (position_ < input_.length && !parameterLiteralStop(input_[position_])) ++position_;
        }
        return Token(TokenKind.name, input_[start .. position_], start);
    }

    private Token shellKeyword(TokenKind kind, string text, size_t start) {
        // These shell-only keywords are Expr_Name tokens in declarations
        // and parameters (see frontend/lexer_def.py's EXPR_WORDS).
        // expressionCommand_ can still be set at the 'elif' after a
        // compact block. Restrict this conversion to binding positions.
        const binding = expressionCommand_ && (previousToken_.kind == TokenKind.varKeyword ||
            previousToken_.kind == TokenKind.constKeyword || previousToken_.kind == TokenKind.comma);
        const asName = !emitNewlines_ || (!commandStart_ && (declarationHeader_ || binding));
        return Token(asName ? TokenKind.name : kind, text, start);
    }

    private Token nextPlainToken() {
        if (position_ == input_.length) {
            return Token(TokenKind.eof, "", position_);
        }

        auto start = position_;
        auto c = input_[position_];

        if ((c == '<' || c == '>') && shellWordMode() && beginsProcessSubstitution())
            return readProcessSubstitutionOpen();

        if (c == '$' && position_ + 1 < input_.length && input_[position_ + 1] == '\'') {
            if (options_ !is null && options_.get("no_parse_osh"))
                throw new LexError("ANSI strings are disabled by no_parse_osh; use b'' or u''");
            return ansiQuotedToken();
        }

        if ((c == 'u' || c == 'b' || c == 'r') &&
                position_ + 1 < input_.length &&
                input_[position_ + 1] == '\'' &&
                (!emitNewlines_ || options_ is null || options_.get("parse_ysh_string"))) {
            return prefixedSingleQuotedToken(c);
        }

        if (c == '\\') {
            if (shellWordMode()) return shellEscapeToken();
            return characterEscapeToken();
        }

        if (c == '`' && (shellWordMode() || atParameterWordTopLevel || inExtendedGlobArm)) {
            checkBacktickOption();
            return Token(TokenKind.backtickSubstitution, readBacktickCommand(input_, position_, false), start);
        }

        if (c == '"') {
            return doubleQuotedToken();
        }

        if (c == '\n') {
            ++position_;
            return Token(TokenKind.newline, "\n", start);
        }

        if (asciiDigit(c)) {
            return numberToken();
        }

        if (identifierStart(c)) {
            ++position_;
            while (position_ < input_.length && identifierContinue(input_[position_])) {
                ++position_;
            }
            auto text = input_[start .. position_];
            if (!expressionMode && position_ < input_.length && !shellWordBoundary(input_[position_]))
                return Token(TokenKind.name, text, start);
            switch (text) {
            case "null":
                return Token(TokenKind.nullKeyword, text, start);
            case "true":
                return Token(TokenKind.trueKeyword, text, start);
            case "false":
                return Token(TokenKind.falseKeyword, text, start);
            case "and":
                return Token(TokenKind.andKeyword, text, start);
            case "or":
                return Token(TokenKind.orKeyword, text, start);
            case "not":
                return Token(TokenKind.notKeyword, text, start);
            case "in":
                return Token(TokenKind.inKeyword, text, start);
            case "if":
                return Token(TokenKind.ifKeyword, text, start);
            case "elif":
                return shellKeyword(TokenKind.elifKeyword, text, start);
            case "else":
                return Token(TokenKind.elseKeyword, text, start);
            case "var":
                return shellKeyword(TokenKind.varKeyword, text, start);
            case "const":
                return shellKeyword(TokenKind.constKeyword, text, start);
            case "setvar":
                return shellKeyword(TokenKind.setvarKeyword, text, start);
            case "setglobal":
                return shellKeyword(TokenKind.setglobalKeyword, text, start);
            case "func":
                return Token(TokenKind.funcKeyword, text, start);
            case "proc":
                return Token(TokenKind.procKeyword, text, start);
            case "return":
                return shellKeyword(TokenKind.returnKeyword, text, start);
            case "while":
                return shellKeyword(TokenKind.whileKeyword, text, start);
            case "for":
                return Token(TokenKind.forKeyword, text, start);
            case "case":
                return shellKeyword(TokenKind.caseKeyword, text, start);
            case "esac":
                return shellKeyword(TokenKind.esacKeyword, text, start);
            case "break":
                return shellKeyword(TokenKind.breakKeyword, text, start);
            case "continue":
                return shellKeyword(TokenKind.continueKeyword, text, start);
            default:
                return Token(TokenKind.name, text, start);
            }
        }

        if (c == '\'') {
            if (position_ + 2 < input_.length && input_[position_ .. position_ + 3] == "'''" &&
                    tripleQuoteAllowed())
                return prefixedTripleQuotedToken(0);
            ++position_;
            auto contentStart = position_;
            while (position_ < input_.length && input_[position_] != '\'') {
                ++position_;
            }
            if (position_ == input_.length) {
                throw new LexError(format(
                    "unterminated single-quoted string at byte %s", start));
            }
            auto text = input_[contentStart .. position_];
            if (expressionStrings) foreach (ch; text)
                if (ch == '\\') throw new LexError("Backslash is ambiguous in implicit raw expression strings; use r''");
            ++position_;
            return Token(TokenKind.stringValue, text, start);
        }

        // Preserve the spelling and offset through the expression parser.
        // Ordinary command words (including filenames) stay literal.
        if (cast(ubyte)c >= 0x80 && !shellWordMode()) {
            auto end = start + 1;
            while (end < input_.length && (cast(ubyte)input_[end] & 0xc0) == 0x80) ++end;
            auto glyph = input_[start .. end];
            TokenKind kind;
            switch (glyph) {
            case "▷": kind = TokenKind.valuePipe; break;
            case "≫": kind = TokenKind.composeThen; break;
            case "∘": kind = TokenKind.compose; break;
            case "×": kind = TokenKind.multiply; break;
            case "…": kind = TokenKind.spread; break;
            case "↦": kind = TokenKind.namedBind; break;
            case "⊢": case "⊣": case "⟪": case "⟫": case "⋆":
                kind = TokenKind.eggexOperator;
                break;
            default: break;
            }
            if (kind != TokenKind.eof) {
                checkKeySuffix(input_, end);
                position_ = end;
                return Token(kind, glyph, start);
            }
        }
        if (startsWith("&&") || startsWith("∧")) {
            auto length = startsWith("&&") ? 2 : "∧".length;
            if (length != 2) checkKeySuffix(input_, start + length);
            position_ += length;
            return Token(TokenKind.andIf, input_[start .. position_], start);
        }
        if (startsWith("||") || startsWith("∨")) {
            auto length = startsWith("||") ? 2 : "∨".length;
            if (length != 2) checkKeySuffix(input_, start + length);
            position_ += length;
            return Token(TokenKind.orIf, input_[start .. position_], start);
        }
        if (startsWith("¬")) {
            if (commandStart_) checkKeySuffix(input_, start + "¬".length);
            position_ += "¬".length;
            return Token(TokenKind.bang, "¬", start);
        }
        if (startsWith("~==")) {
            position_ += 3;
            return Token(TokenKind.approximateEqual, "~==", start);
        }
        if (startsWith("!==")) {
            position_ += 3;
            return Token(TokenKind.notDoubleEqual, "!==", start);
        }
        if (startsWith("===")) {
            position_ += 3;
            return Token(TokenKind.tripleEqual, "===", start);
        }
        if (startsWith("//")) {
            position_ += 2;
            return Token(TokenKind.slashSlash, "//", start);
        }
        if (startsWith("**")) {
            position_ += 2;
            return Token(TokenKind.starStar, "**", start);
        }
        if (startsWith("++")) {
            position_ += 2;
            return Token(TokenKind.plusPlus, "++", start);
        }
        if (startsWith("=>")) {
            position_ += 2;
            return Token(TokenKind.fatArrow, "=>", start);
        }
        if (startsWith("->")) {
            position_ += 2;
            return Token(TokenKind.thinArrow, "->", start);
        }
        if (startsWith("...")) {
            position_ += 3;
            return Token(TokenKind.ellipsis, "...", start);
        }
        if (startsWith("..<")) {
            position_ += 3;
            return Token(TokenKind.dotDotLess, "..<", start);
        }
        if (startsWith("..=")) {
            position_ += 3;
            return Token(TokenKind.dotDotEqual, "..=", start);
        }
        if (startsWith("<<<")) {
            position_ += 3;
            return Token(TokenKind.tripleLess, "<<<", start);
        }
        if (startsWith("<<")) {
            position_ += 2;
            return Token(TokenKind.shiftLeft, "<<", start);
        }
        if (startsWith(">>")) {
            position_ += 2;
            return Token(TokenKind.shiftRight, ">>", start);
        }
        if (shellWordMode()) {
            if (startsWith("|&")) {
                position_ += 2;
                return Token(TokenKind.pipeAmp, "|&", start);
            }
            if (startsWith(">|")) {
                position_ += 2;
                return Token(TokenKind.clobber, ">|", start);
            }
            if (startsWith("<>")) {
                position_ += 2;
                return Token(TokenKind.lessGreater, "<>", start);
            }
            if (startsWith("&>>")) {
                position_ += 3;
                return Token(TokenKind.ampShiftRight, "&>>", start);
            }
            if (startsWith("&>")) {
                position_ += 2;
                return Token(TokenKind.ampGreater, "&>", start);
            }
        }
        if (startsWith("<=")) {
            position_ += 2;
            return Token(TokenKind.lessEqual, "<=", start);
        }
        if (startsWith(">=")) {
            position_ += 2;
            return Token(TokenKind.greaterEqual, ">=", start);
        }

        ++position_;
        switch (c) {
        case '+':
            return Token(TokenKind.plus, "+", start);
        case '-':
            return Token(TokenKind.minus, "-", start);
        case '*':
            return Token(TokenKind.star, "*", start);
        case '/':
            return Token(TokenKind.slash, "/", start);
        case '%':
            return Token(TokenKind.percent, "%", start);
        case '&':
            return Token(TokenKind.amp, "&", start);
        case '|':
            return Token(TokenKind.pipe, "|", start);
        case '^':
            return Token(TokenKind.caret, "^", start);
        case '~':
            return Token(TokenKind.tilde, "~", start);
        case '<':
            return Token(TokenKind.less, "<", start);
        case '>':
            return Token(TokenKind.greater, ">", start);
        case '=':
            return Token(TokenKind.equal, "=", start);
        case '!':
            return Token(TokenKind.bang, "!", start);
        case '(':
            return Token(TokenKind.leftParen, "(", start);
        case ')':
            return Token(TokenKind.rightParen, ")", start);
        case '[':
            return Token(TokenKind.leftBracket, "[", start);
        case ']':
            return Token(TokenKind.rightBracket, "]", start);
        case '{':
            return Token(TokenKind.leftBrace, "{", start);
        case '}':
            return Token(TokenKind.rightBrace, "}", start);
        case '.':
            return Token(TokenKind.dot, ".", start);
        case ':':
            return Token(TokenKind.colon, ":", start);
        case ',':
            return Token(TokenKind.comma, ",", start);
        case '@':
            return Token(TokenKind.at, "@", start);
        case '$':
            return Token(TokenKind.dollar, "$", start);
        case '?':
            return Token(TokenKind.question, "?", start);
        case ';':
            return Token(TokenKind.semicolon, ";", start);
        case '#':
            return Token(TokenKind.name, "#", start);
        default:
            if ((c == '\r' || c == '\v' || c == '\f') && shellWordMode())
                return Token(TokenKind.name, input_[start .. position_], start);
            if (cast(ubyte)c >= 0x80 && shellWordMode()) {
                if (input_[start .. $].startsWith("✱")) checkKeySuffix(input_, start + "✱".length);
                if (commandStart_ && input_[start .. $].startsWith("⟦")) checkKeySuffix(input_, start + "⟦".length);
                while (position_ < input_.length && (cast(ubyte)input_[position_] & 0xc0) == 0x80)
                    ++position_;
                return Token(TokenKind.name, input_[start .. position_], start);
            }
            if (cast(ubyte)c >= 0x80) {
                // Interpolating the first byte of an unexpected UTF-8 scalar
                // corrupts stderr. Keep the original byte coordinate.
                import std.utf : decode, UTFException;
                size_t end = start;
                LexError error;
                try {
                    auto cp = decode(input_, end);
                    error = new LexError(format("unexpected U+%04X", cast(uint)cp));
                } catch (UTFException e) {
                    error = new LexError(format("invalid byte 0x%02X", cast(ubyte)c));
                    end = start + 1;
                }
                error.locate(input_, start, end - start);
                error.sourceSpan.showByteColumn = true;
                throw error;
            }
            throw new LexError(format("unexpected byte '%s' at byte %s", c, start));
        }
    }

    private bool skipTrivia() {
        bool separated;
        while (position_ < input_.length) {
            auto c = input_[position_];

            // A physical line continuation disappears in both shell and
            // expression mode. Inspection recovers it from the source gap.
            if (c == '\\' && position_ + 1 < input_.length &&
                    input_[position_ + 1] == '\n') {
                newlineState_ = 0;
                position_ += 2;
                continue;
            }

            if (c == ' ' || c == '\t' || (c == '\r' && !shellWordMode())) {
                ++position_;
                separated = true;
                continue;
            }

            if (c == '\n') {
                if (emitNewlines_) {
                    return separated;
                }
                ++position_;
                continue;
            }

            auto boundary = boundaries_.length ? boundaries_[$ - 1]
                : Boundary(TokenKind.eof, false, !emitNewlines_ || expressionCommand_);
            bool wordBoundary = position_ == 0 || " \t\n;|&()<>".indexOf(input_[position_ - 1]) >= 0;
            if (c == '#' && !boundary.parameter && (boundary.expression || wordBoundary)) {
                newlineState_ = 0;
                // Leave the LF for the command parser. Byte search also works
                // when a comment contains non-UTF-8 data.
                const lf = input_[position_ .. $].indexOf('\n');
                position_ = lf < 0 ? input_.length : position_ + lf;
                if (emitNewlines_) {
                    return separated;
                }
                continue;
            }

            return separated;
        }
        return separated;
    }

    private bool startsWith(string spelling) const {
        if (position_ + spelling.length > input_.length) {
            return false;
        }
        return input_[position_ .. position_ + spelling.length] == spelling;
    }

    private void scanDecimalIntPart() {
        assert(position_ < input_.length && asciiDigit(input_[position_]));
        ++position_;
        while (position_ < input_.length) {
            if (asciiDigit(input_[position_])) {
                ++position_;
                continue;
            }
            if (input_[position_] == '_' && position_ + 1 < input_.length &&
                    asciiDigit(input_[position_ + 1])) {
                position_ += 2;
                continue;
            }
            return;
        }
    }

    private Token numberToken() {
        auto start = position_;
        if (!expressionMode) {
            // Shell words are bytes, even when they begin like an invalid
            // numeric literal (for example a commit ID starting with 0b).
            // Keep decimal descriptor prefixes as integer tokens; adjacent
            // word fragments are joined by the command-word evaluator.
            while (position_ < input_.length && asciiDigit(input_[position_])) ++position_;
            return Token(TokenKind.integer, input_[start .. position_], start);
        }
        if (position_ + 1 < input_.length && input_[position_] == '0' &&
                (input_[position_ + 1] == 'b' || input_[position_ + 1] == 'o' ||
                 input_[position_ + 1] == 'x')) {
            auto prefix = input_[position_ + 1];
            uint radix = prefix == 'b' ? 2 : prefix == 'o' ? 8 : 16;
            position_ += 2;
            bool digit;
            bool separator;
            while (position_ < input_.length) {
                auto ch = input_[position_];
                if (ch == '_') {
                    if (!digit || separator) throw new LexError("invalid integer separator");
                    separator = true;
                    ++position_;
                    continue;
                }
                if (!hexDigit(ch) || hexValue(ch) >= radix) break;
                digit = true;
                separator = false;
                ++position_;
            }
            if (!digit || separator) throw new LexError("invalid base-prefixed integer");
            return Token(TokenKind.integer, input_[start .. position_], start);
        }
        scanDecimalIntPart();
        bool isFloat = false;

        if (position_ + 1 < input_.length && input_[position_] == '.' &&
                asciiDigit(input_[position_ + 1])) {
            isFloat = true;
            ++position_;
            scanDecimalIntPart();
        }

        if (position_ < input_.length &&
                (input_[position_] == 'e' || input_[position_] == 'E')) {
            auto exponentStart = position_;
            size_t p = position_ + 1;
            if (p < input_.length && (input_[p] == '+' || input_[p] == '-')) {
                ++p;
            }
            if (p < input_.length && asciiDigit(input_[p])) {
                isFloat = true;
                position_ = p + 1;
                while (position_ < input_.length && asciiDigit(input_[position_])) {
                    ++position_;
                }
            } else {
                position_ = exponentStart;
            }
        }

        auto text = input_[start .. position_];
        return Token(isFloat ? TokenKind.floating : TokenKind.integer, text, start);
    }

    private Token shellEscapeToken() {
        auto start = position_++;
        if (position_ == input_.length) throw new LexError("Backslash at end of shell word");
        if (startsWith("✱")) {
            position_ += "✱".length;
            return Token(TokenKind.charValue, "✱", start);
        }
        auto escaped = input_[position_++];
        if (options_ !is null && options_.get("no_parse_backslash") &&
                " !\"#$%&'()*+,:;<=>?@[\\]^_`{|}~".indexOf(escaped) < 0)
            throw new LexError("Invalid char escape in unquoted word (OILS-ERR-13)");
        return Token(TokenKind.charValue, input_[start + 1 .. position_], start);
    }

    private Token characterEscapeToken() {
        auto start = position_;
        ++position_; // backslash
        if (position_ >= input_.length) {
            throw new LexError(format(
                "backslash at end of input at byte %s", start));
        }

        auto escape = input_[position_++];
        string text;

        switch (escape) {
        case 'a':
            text ~= cast(char)0x07;
            break;
        case 'b':
            text ~= cast(char)0x08;
            break;
        case 'e':
        case 'E':
            text ~= cast(char)0x1b;
            break;
        case 'f':
            text ~= cast(char)0x0c;
            break;
        case 'n':
            text ~= '\n';
            break;
        case 'r':
            text ~= '\r';
            break;
        case 't':
            text ~= '\t';
            break;
        case 'v':
            text ~= cast(char)0x0b;
            break;
        case '\\':
            text ~= '\\';
            break;
        case '\n':
            // Shell line continuation contributes no byte to the word.
            break;
        case 'x':
        case 'y':
            if (position_ + 1 >= input_.length ||
                    !hexDigit(input_[position_]) ||
                    !hexDigit(input_[position_ + 1])) {
                throw new LexError(format(
                    "hex escape requires exactly two hex digits at byte %s", start));
            }
            auto byteValue = (hexValue(input_[position_]) << 4) |
                hexValue(input_[position_ + 1]);
            text ~= cast(char)byteValue;
            position_ += 2;
            break;
        case 'U':
            // The uppercase spelling is a Unicode token only before '{'.
            // Preserve ordinary escaped U in other lexical contexts.
            if (position_ >= input_.length || input_[position_] != '{') {
                text ~= escape;
                break;
            }
            goto case 'u';
        case 'u':
            if (position_ >= input_.length || input_[position_] != '{') {
                throw new LexError(format(
                    "expected '{' after \\u at byte %s", start));
            }
            ++position_;
            uint codePoint;
            size_t digits;
            while (position_ < input_.length && input_[position_] != '}') {
                if (!hexDigit(input_[position_]) || digits >= 6) {
                    throw new LexError(format(
                        "invalid \\u{...} escape at byte %s", start));
                }
                codePoint = codePoint * 16 + hexValue(input_[position_]);
                ++position_;
                ++digits;
            }
            if (position_ >= input_.length || digits == 0) {
                throw new LexError(format(
                    "unterminated \\u{...} escape at byte %s", start));
            }
            ++position_; // }
            appendUtf8(text, codePoint);
            break;
        default:
            // Preserve the literal spelling of escaped punctuation.
            text ~= escape;
            break;
        }

        return Token(TokenKind.charValue, text, start);
    }

    private Token ansiQuotedToken() {
        auto start = position_;
        position_ += 2;
        string text;
        while (position_ < input_.length) {
            char ch = input_[position_++];
            if (ch == '\'') return Token(TokenKind.stringValue, text, start);
            if (ch != '\\') { text ~= ch; continue; }
            if (position_ == input_.length) break;
            ch = input_[position_++];
            switch (ch) {
            case '\\': case '\'': case '"': text ~= ch; break;
            case 'a': text ~= cast(char)7; break;
            case 'b': text ~= '\b'; break;
            case 'e': case 'E': text ~= cast(char)27; break;
            case 'f': text ~= '\f'; break;
            case 'n': text ~= '\n'; break;
            case 'r': text ~= '\r'; break;
            case 't': text ~= '\t'; break;
            case 'v': text ~= cast(char)11; break;
            case 'x': case 'u': case 'U':
                auto limit = ch == 'x' ? 2 : ch == 'u' ? 4 : 8;
                uint code;
                size_t count;
                while (count < limit && position_ < input_.length && hexDigit(input_[position_])) {
                    code = code * 16 + hexValue(input_[position_++]);
                    ++count;
                }
                if (!count) { text ~= '\\'; text ~= ch; }
                else if (ch == 'x') text ~= cast(char)code;
                else if (options_ !is null && !options_.get("no_parse_backslash")) {
                    import yshd.io_ysh : appendShellEscape;
                    appendShellEscape(text, code);
                } else appendUtf8(text, code);
                break;
            default:
                if (ch >= '0' && ch <= '7') {
                    uint code = ch - '0';
                    size_t count = 1;
                    while (count < 3 && position_ < input_.length && input_[position_] >= '0' && input_[position_] <= '7') {
                        code = code * 8 + input_[position_++] - '0';
                        ++count;
                    }
                    text ~= cast(char)code;
                } else { text ~= '\\'; text ~= ch; }
                break;
            }
        }
        throw new LexError("unterminated ANSI quoted string");
    }

    private static bool hexDigit(char c) {
        return (c >= '0' && c <= '9') ||
            (c >= 'a' && c <= 'f') ||
            (c >= 'A' && c <= 'F');
    }

    private static uint hexValue(char c) {
        if (c >= '0' && c <= '9') {
            return cast(uint)(c - '0');
        }
        if (c >= 'a' && c <= 'f') {
            return cast(uint)(10 + c - 'a');
        }
        return cast(uint)(10 + c - 'A');
    }

    private static void appendUtf8(ref string result, uint codePoint) {
        if (codePoint > 0x10ffff ||
                (codePoint >= 0xd800 && codePoint <= 0xdfff)) {
            throw new LexError("invalid Unicode scalar in string literal");
        }

        if (codePoint <= 0x7f) {
            result ~= cast(char)codePoint;
        } else if (codePoint <= 0x7ff) {
            result ~= cast(char)(0xc0 | (codePoint >> 6));
            result ~= cast(char)(0x80 | (codePoint & 0x3f));
        } else if (codePoint <= 0xffff) {
            result ~= cast(char)(0xe0 | (codePoint >> 12));
            result ~= cast(char)(0x80 | ((codePoint >> 6) & 0x3f));
            result ~= cast(char)(0x80 | (codePoint & 0x3f));
        } else {
            result ~= cast(char)(0xf0 | (codePoint >> 18));
            result ~= cast(char)(0x80 | ((codePoint >> 12) & 0x3f));
            result ~= cast(char)(0x80 | ((codePoint >> 6) & 0x3f));
            result ~= cast(char)(0x80 | (codePoint & 0x3f));
        }
    }

    private struct QuotedPartSpan {
        size_t start;
        size_t end;
    }

    // Literal runs end at a newline or a non-literal part. Only a run
    // starting in column zero can lose the closing delimiter's indentation.
    private static string trimTripleQuoted(string raw, const(QuotedPartSpan)[] parts) {
        auto first = raw[0 .. parts.length ? parts[0].start : $];
        const newline = first.indexOf('\n');
        if (newline >= 0) first = first[0 .. newline + 1];
        auto last = raw[parts.length ? parts[$ - 1].end : 0 .. $];
        if (last.length && last[$ - 1] == '\n') last = null;
        else last = last[last.lastIndexOf('\n') + 1 .. $];
        auto margins = TripleQuoteMargins(first, last, first.length < raw.length);
        const start = margins.skipFirst ? first.length : 0;
        auto indent = margins.indent;
        auto body = raw[start .. $ - indent.length];
        if (indent.length == 0) {
            return body.idup;
        }

        string result;
        size_t lineStart;
        size_t partIndex;
        while (lineStart < body.length) {
            size_t lineEnd = lineStart;
            while (lineEnd < body.length && body[lineEnd] != '\n') {
                ++lineEnd;
            }

            auto line = body[lineStart .. lineEnd];
            const rawLineStart = start + lineStart;
            while (partIndex < parts.length && parts[partIndex].end <= rawLineStart) ++partIndex;
            const literalLine = partIndex == parts.length || rawLineStart <= parts[partIndex].start;
            if (rawLineStart && literalLine && line.startsWith(indent)) {
                line = line[indent.length .. $];
            }
            result ~= line;

            if (lineEnd < body.length) {
                result ~= '\n';
                lineStart = lineEnd + 1;
            } else {
                lineStart = lineEnd;
            }
        }
        return result;
    }

    // Ordinary and triple-quoted J8 strings share the same escape rules.
    private static void decodeJ8Escape(string raw, char prefix, size_t sourceStart,
            ref size_t p, ref string text) {
        auto escape = raw[p + 1];
        switch (escape) {
        case '\\':
            text ~= '\\';
            p += 2;
            break;
        case '\'':
            text ~= '\'';
            p += 2;
            break;
        case '"': text ~= '"'; p += 2; break;
        case 'b': text ~= '\b'; p += 2; break;
        case 'f': text ~= '\f'; p += 2; break;
        case 'n':
            text ~= '\n';
            p += 2;
            break;
        case 'r':
            text ~= '\r';
            p += 2;
            break;
        case 't':
            text ~= '\t';
            p += 2;
            break;
        case '/': text ~= '/'; p += 2; break;
        case 'U':
        case 'u':
            if (p + 2 >= raw.length || raw[p + 2] != '{') {
                throw new LexError(format(
                    "expected '{' after \\u at byte %s",
                    sourceStart + p));
            }
            size_t q = p + 3;
            uint codePoint;
            size_t digits;
            while (q < raw.length && raw[q] != '}') {
                if (!hexDigit(raw[q]) || digits >= 6) {
                    throw new LexError(format(
                        "invalid \\u{...} escape at byte %s",
                        sourceStart + p));
                }
                codePoint = codePoint * 16 + hexValue(raw[q]);
                ++q;
                ++digits;
            }
            if (q >= raw.length || digits == 0) {
                throw new LexError(format(
                    "unterminated \\u{...} escape at byte %s",
                    sourceStart + p));
            }
            appendUtf8(text, codePoint);
            p = q + 1;
            break;
        case 'y':
            if (prefix != 'b') {
                throw new LexError(format(
                    "\\y byte escape requires b'' at byte %s",
                    sourceStart + p));
            }
            if (p + 3 >= raw.length ||
                    !hexDigit(raw[p + 2]) ||
                    !hexDigit(raw[p + 3])) {
                throw new LexError(format(
                    "\\y requires exactly two hex digits at byte %s",
                    sourceStart + p));
            }
            auto byteValue = (hexValue(raw[p + 2]) << 4) |
                hexValue(raw[p + 3]);
            text ~= cast(char)byteValue;
            p += 4;
            break;
        default:
            throw new LexError(format(
                "invalid escape '\\%s' in %s string at byte %s",
                escape, prefix, sourceStart + p));
        }
    }

    private string decodeJ8StringContent(string raw, char prefix,
            size_t sourceStart) {
        if (prefix == 'r') {
            return raw.idup;
        }

        string text;
        size_t p;
        while (p < raw.length) {
            auto c = raw[p];
            if (c != '\\') {
                text ~= c;
                ++p;
                continue;
            }
            if (p + 1 >= raw.length) {
                throw new LexError(format(
                    "unterminated %s string escape at byte %s",
                    prefix, sourceStart + p));
            }

            decodeJ8Escape(raw, prefix, sourceStart, p, text);
        }
        return text;
    }

    // Check literal bytes before dedenting or decoding escapes. An encoded
    // surrogate or out-of-range scalar is just as invalid as its \u escape.
    // Byte and raw literals do not acquire a Unicode-only restriction.
    private size_t unicodeLiteralWidth() {
        import yshd.io_ysh : utf8ScalarLength;
        auto width = utf8ScalarLength(input_, position_);
        if (!width)
            throw new LexError(format("Invalid UTF-8 in Unicode literal at byte %s", position_));
        return width;
    }

    private Token prefixedTripleQuotedToken(char prefix) {
        auto start = position_;
        position_ += prefix ? 4 : 3;
        auto contentStart = position_;
        QuotedPartSpan[] parts;

        while (position_ + 2 < input_.length) {
            if (input_[position_ .. position_ + 3] == "'''") {
                auto raw = input_[contentStart .. position_];
                position_ += 3;
                auto trimmed = trimTripleQuoted(raw, parts);
                if (!prefix && expressionStrings) foreach (ch; trimmed)
                    if (ch == '\\') throw new LexError("Backslash is ambiguous in implicit raw expression strings; use r'''");
                auto text = decodeJ8StringContent(
                    trimmed, prefix ? prefix : 'r', contentStart);
                return Token(TokenKind.stringValue, text, start);
            }
            if ((prefix == 'u' || prefix == 'b') && input_[position_] == '\\') {
                const begin = position_;
                string ignored;
                decodeJ8Escape(input_, prefix, 0, position_, ignored);
                parts ~= QuotedPartSpan(begin - contentStart, position_ - contentStart);
                continue;
            }
            if (input_[position_] == '\'')
                parts ~= QuotedPartSpan(position_ - contentStart, position_ + 1 - contentStart);
            position_ += prefix == 'u' ? unicodeLiteralWidth() : 1;
        }

        position_ = input_.length;
        throw new LexError(format(
            "unterminated triple-quoted %s string at byte %s",
            prefix, start));
    }

    /// Translate J8-style r'', u'', and b'' literals exposed by YSH,
    /// including their triple-quoted forms.
    private Token prefixedSingleQuotedToken(char prefix) {
        auto start = position_;
        if (position_ + 3 < input_.length &&
                input_[position_ + 1 .. position_ + 4] == "'''" && tripleQuoteAllowed()) {
            return prefixedTripleQuotedToken(prefix);
        }
        position_ += 2; // prefix and opening quote

        string text;
        while (position_ < input_.length) {
            auto c = input_[position_];

            if (c == '\'') {
                ++position_;
                return Token(TokenKind.stringValue, text, start);
            }

            if (prefix == 'r' || c != '\\') {
                const width = prefix == 'u' ? unicodeLiteralWidth() : 1;
                text ~= input_[position_ .. position_ + width];
                position_ += width;
                continue;
            }

            if (position_ + 1 >= input_.length) {
                throw new LexError(format(
                    "unterminated %s string at byte %s", prefix, start));
            }

            decodeJ8Escape(input_, prefix, 0, position_, text);
        }

        throw new LexError(format(
            "unterminated %s string at byte %s", prefix, start));
    }

    private void skipQuotedSpan(char quote, size_t start) {
        ++position_; // opening quote
        while (position_ < input_.length) {
            if (input_[position_] == '\\') {
                if (position_ + 1 >= input_.length) {
                    break;
                }
                position_ += 2;
                continue;
            }
            if (input_[position_] == quote) {
                ++position_;
                return;
            }
            ++position_;
        }
        throw new LexError(format(
            "unterminated quote in substitution at byte %s", start));
    }

    private void skipDollarDelimited(char open, char close, size_t start) {
        // position_ is on the dollar byte and the next byte is OPEN.
        position_ += 2;
        int depth = 1;
        while (position_ < input_.length) {
            auto ch = input_[position_];
            if (ch == '\\') {
                if (position_ + 1 >= input_.length) {
                    break;
                }
                position_ += 2;
                continue;
            }
            if (ch == '\'' || ch == '"') {
                skipQuotedSpan(ch, position_);
                continue;
            }
            if ((ch == 'u' || ch == 'b' || ch == 'r') &&
                    position_ + 1 < input_.length &&
                    input_[position_ + 1] == '\'') {
                ++position_;
                skipQuotedSpan('\'', position_);
                continue;
            }
            if (ch == open) {
                ++depth;
                ++position_;
                continue;
            }
            if (ch == close) {
                --depth;
                ++position_;
                if (depth == 0) {
                    return;
                }
                continue;
            }
            ++position_;
        }
        unfinishedSubstitution = start;
        throw new LexError(format(
            "unterminated substitution at byte %s", start));
    }

    private Token doubleQuotedToken() {
        auto start = position_;
        bool triple = position_ + 2 < input_.length && input_[position_ .. position_ + 3] == "\"\"\"" &&
            tripleQuoteAllowed();
        position_ += triple ? 3 : 1;
        auto contentStart = position_;
        QuotedPartSpan[] parts;
        while (position_ < input_.length) {
            if (input_[position_] == '`') {
                checkBacktickOption();
                auto commandStart = position_;
                readBacktickCommand(input_, position_, true);
                if (triple) parts ~= QuotedPartSpan(commandStart - contentStart, position_ - contentStart);
                continue;
            }
            if (input_[position_] == '$' &&
                    position_ + 1 < input_.length &&
                    "[({".indexOf(input_[position_ + 1]) >= 0) {
                auto open = input_[position_ + 1];
                if (open == '{') {
                    auto substitutionStart = position_;
                    try position_ = bracedParameterClose(position_ + 1, true) + 1;
                    catch (ExpressionHereDocumentError error) { throw error; }
                    catch (YshError error) {
                        previewParameterCapture(substitutionStart + 2, true);
                        position_ = input_.length;
                        throw error;
                    }
                    if (triple) parts ~= QuotedPartSpan(substitutionStart - contentStart, position_ - contentStart);
                    continue;
                }
                if (open == '(' && !startsWith("$((")) {
                    // Here-document bytes can contain unmatched quotes and
                    // parentheses that do not close the command or the word.
                    import yshd.program : scanQuotedCommand;
                    auto policy = expressionMode || previewsExpressionCapture
                        ? HereDocumentPolicy.disallow : hereDocumentPolicy_;
                    size_t required;
                    auto end = scanQuotedCommand(input_, position_ + 2, options_, policy,
                        documentPreview_, newlineErrorOffset_, captureBoundaries, &required);
                    if (required > captureReadEnd) captureReadEnd = required;
                    if (end != size_t.max) {
                        if (triple) parts ~= QuotedPartSpan(position_ - contentStart, end + 1 - contentStart);
                        position_ = end + 1;
                        continue;
                    }
                }
                if (captureBoundaries !is null) captureReadEnd = input_.length;
                auto close = open == '[' ? ']' : ')';
                const begin = position_;
                skipDollarDelimited(open, close, position_);
                if (triple) parts ~= QuotedPartSpan(begin - contentStart, position_ - contentStart);
                continue;
            }
            if (input_[position_] == '"' && (!triple ||
                    (position_ + 2 < input_.length && input_[position_ .. position_ + 3] == "\"\"\""))) {
                auto text = input_[contentStart .. position_];
                position_ += triple ? 3 : 1;
                if (triple) text = trimTripleQuoted(text, parts);
                return Token(TokenKind.doubleQuoted, text, start);
            }
            if (triple && input_[position_] == '$' && position_ + 1 < input_.length) {
                auto end = position_ + 1;
                if (identifierStart(input_[end])) {
                    do { ++end; } while (end < input_.length && identifierContinue(input_[end]));
                } else if ("0123456789@*?#$!-".indexOf(input_[end]) >= 0) ++end;
                parts ~= QuotedPartSpan(position_ - contentStart, end - contentStart);
                position_ = end;
                continue;
            }
            if (input_[position_] == '\\') {
                if (position_ + 1 == input_.length) {
                    break;
                }
                if (triple) parts ~= QuotedPartSpan(position_ - contentStart, position_ + 2 - contentStart);
                position_ += 2;
            } else {
                if (triple && input_[position_] == '"')
                    parts ~= QuotedPartSpan(position_ - contentStart, position_ + 1 - contentStart);
                ++position_;
            }
        }
        throw new LexError(format(
            "unterminated double-quoted string at byte %s", start));
    }

    private void checkBacktickOption() {
        if (expressionMode || (options_ !is null && options_.get("no_parse_backticks")))
            throw new LexError("Backtick should be $(cmd) or \\` (no_parse_backticks, OILS-ERR-18)");
    }

}

// The OSH Backtick mode removes only escapes for dollar, backtick, and
// backslash, plus escaped double quotes inside a double-quoted word.
package string readBacktickCommand(string source, ref size_t position, bool quoted) {
    auto start = ++position;
    string command;
    while (position < source.length) {
        auto ch = source[position];
        if (ch == '`') {
            auto tail = source[start .. position++];
            return command.length ? command ~ tail : tail;
        }
        if (ch == '\\' && position + 1 < source.length) {
            auto next = source[position + 1];
            if ("$`\\".indexOf(next) >= 0 || (quoted && next == '"')) {
                command ~= source[start .. position] ~ next;
                position += 2;
                start = position;
                continue;
            }
        }
        ++position;
    }
    throw new LexError("Unexpected EOF while looking for closing backtick");
}

unittest {
    import std.exception : assertThrown;
    auto maximum = "\xf4\x8f\xbf\xbf";
    foreach (delimiter; ["'", "'''"]) {
        auto start = "u" ~ delimiter ~ "before\\n";
        assert((new Lexer(start ~ maximum ~ delimiter)).next().text == "before\n" ~ maximum);
        foreach (bad; ["\xf4\x90\x80\x80", "\xed\xa0\x80", "\xc0\x80", "\xe0\x80\xaf",
                       "\xf0\x9f", "\x80", "\xff", "\\u{dfff}", "\\u{110000}"]) {
            assertThrown!LexError((new Lexer(start ~ bad ~ delimiter)).next());
        }
        assert((new Lexer("b" ~ delimiter ~ "\\yff" ~ delimiter)).next().text == "\xff");
        assert((new Lexer("r" ~ delimiter ~ "\xff" ~ delimiter)).next().text == "\xff");
    }
}

unittest {
    auto exprLexer = new Lexer("var + 1\n2");
    assert(exprLexer.next().kind == TokenKind.name);
    assert(exprLexer.next().kind == TokenKind.plus);
    assert(exprLexer.next().kind == TokenKind.integer);
    assert(exprLexer.next().kind == TokenKind.integer);

    auto charLexer = new Lexer("\\u{3bc} \\y41 \\n \\*");
    assert(charLexer.next().text == "μ");
    assert(charLexer.next().text == "A");
    assert(charLexer.next().text == "\n");
    assert(charLexer.next().text == "*");

    auto tripleLexer = new Lexer(
        "u'''\n  alpha\n  \\u{3bc}\n  ''' " ~
        "b'''\n  \\y61\n  ''' " ~
        "r'''\n  \\u{61}\n  '''");
    assert(tripleLexer.next().text == "alpha\nμ\n");
    assert(tripleLexer.next().text == "a\n");
    assert(tripleLexer.next().text == "\\u{61}\n");

    // Leading/trailing whitespace is significant in a single literal
    // token, and a first line after the opener does not start in column 0.
    assert((new Lexer("''' '''")).next().text == " ");
    assert((new Lexer("'''\n'''")).next().text == "\n");
    assert((new Lexer("'''  one\n  two\n  '''")).next().text == "  one\ntwo\n");
    assert((new Lexer(`"""  $name  """`)).next().text == "$name");
    assert((new Lexer(`""" $(echo ok) """`)).next().text == "$(echo ok)");
    assert((new Lexer(`u'''  \u{3bc}  '''`)).next().text == "μ");
    assert((new Lexer(`b'''a\'''b'''`)).next().text == "a'''b");

    auto stringLexer = new Lexer("u'\\u{3bc}' b'\\yff' r'raw \\u{61}'");
    auto unicodeString = stringLexer.next();
    assert(unicodeString.kind == TokenKind.stringValue);
    assert(unicodeString.text == "μ");
    auto byteString = stringLexer.next();
    assert(byteString.kind == TokenKind.stringValue);
    assert(byteString.text.length == 1);
    assert(cast(ubyte)byteString.text[0] == 0xff);
    auto rawString = stringLexer.next();
    assert(rawString.kind == TokenKind.stringValue);
    assert(rawString.text == "raw \\u{61}");

    auto nestedDouble = new Lexer("\"value $[d[\"key\"]] and $(printf x)\"");
    auto nestedToken = nestedDouble.next();
    assert(nestedToken.kind == TokenKind.doubleQuoted);
    assert(nestedToken.text == "value $[d[\"key\"]] and $(printf x)");

    auto commandLexer = new Lexer("var x = 1 # comment\nsetvar x = 2\n", true);
    assert(commandLexer.next().kind == TokenKind.varKeyword);
    assert(commandLexer.next().kind == TokenKind.name);
    assert(commandLexer.next().kind == TokenKind.equal);
    assert(commandLexer.next().kind == TokenKind.integer);
    assert(commandLexer.next().kind == TokenKind.newline);
    assert(commandLexer.next().kind == TokenKind.setvarKeyword);
}

unittest {
    import std.array : replicate;
    // Ignore syntax and arbitrary bytes inside a comment. A backslash
    // immediately before the LF does not turn it into a continuation.
    auto comment = "# } $( " ~ "x".replicate(2048) ~ "\xff\\";
    auto lexer = new Lexer(comment ~ "\nvar x = '# word' # eof", true);
    auto lf = lexer.next();
    assert(lf.kind == TokenKind.newline && lf.offset == comment.length);
    assert(lexer.next().kind == TokenKind.varKeyword);
    assert(lexer.next().text == "x");
    assert(lexer.next().kind == TokenKind.equal);
    auto quoted = lexer.next();
    assert(quoted.kind == TokenKind.stringValue && quoted.text == "# word");
    assert(lexer.next().kind == TokenKind.eof);
    assert((new Lexer(comment, true)).next().kind == TokenKind.eof);
}

unittest {
    alias Kind = TokenKind;
    auto lexer = new Lexer("p@(a ( # <<||+(b|$(echo c))) @(seq 3) | next", true);
    assert(lexer.next().text == "p");
    assert(lexer.next().kind == Kind.extendedGlobOpen);
    assert(lexer.next().text == "a ( # <<");
    assert(lexer.next().kind == Kind.extendedGlobPipe);
    assert(lexer.next().kind == Kind.extendedGlobPipe);
    assert(lexer.next().kind == Kind.extendedGlobOpen);
    assert(lexer.next().text == "b");
    assert(lexer.next().kind == Kind.extendedGlobPipe);
    assert(lexer.next().kind == Kind.dollar);
    assert(lexer.next().kind == Kind.leftParen);
    assert(lexer.next().text == "echo");
    assert(lexer.next().text == "c");
    assert(lexer.next().kind == Kind.rightParen);
    assert(lexer.next().kind == Kind.extendedGlobClose);
    assert(lexer.next().kind == Kind.extendedGlobClose);
    assert(lexer.next().kind == Kind.at);
    assert(lexer.canOpenLeadingAtExtendedGlob);
    assert(lexer.next().kind == Kind.leftParen);
    assert(lexer.next().text == "seq");
    assert(lexer.next().text == "3");
    assert(lexer.next().kind == Kind.rightParen);
    assert(lexer.next().kind == Kind.pipe);

    auto leading = new Lexer("@($word|\\)x)", true);
    assert(leading.next().kind == Kind.at && leading.canOpenLeadingAtExtendedGlob);
    assert(leading.openLeadingAtExtendedGlob().text == "@(");
    assert(leading.next().kind == Kind.dollar);
    leading.skipScalarExpansion(7);
    assert(leading.next().kind == Kind.extendedGlobPipe);
    assert(leading.next().text == ")");
    assert(leading.next().text == "x");
    assert(leading.next().kind == Kind.extendedGlobClose);

    auto expression = new Lexer("var x = 2*(3)", true);
    foreach (kind; [Kind.varKeyword, Kind.name, Kind.equal, Kind.integer, Kind.star, Kind.leftParen])
        assert(expression.next().kind == kind);

    auto literals = new Lexer(",($.|$|x\\`)", true);
    assert(literals.next().kind == Kind.extendedGlobOpen);
    assert(literals.next().text == "$" && literals.next().text == "." &&
        literals.next().kind == Kind.extendedGlobPipe);
    assert(literals.next().text == "$" && literals.next().kind == Kind.extendedGlobPipe);
    assert(literals.next().text == "x" && literals.next().text == "`");
    assert(literals.next().kind == Kind.extendedGlobClose);
}

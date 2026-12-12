module yshd.eggex;

import std.conv : to;
import std.algorithm : sort;
import std.string : indexOf, toStringz, startsWith;
import std.utf : byDchar;
import std.range : walkLength;
import yshd.expr : ParseError, resolveCaptureConversion;
import yshd.lexer : Lexer, Token, TokenKind, bracedUnicode, characterId;
import yshd.options : ShellOptions;
import yshd.libc_patterns : regex_t, regmatch_t, regcomp, regexec, regfree,
    regerror, REG_EXTENDED, REG_ICASE, REG_NEWLINE, REG_NOTBOL, reg_errcode_t;
import yshd.state : Memory, RegexMatch;
import yshd.syntax_tree : SyntaxNode, SyntaxField;
import yshd.value : Value, ValueKind, YshError, YshTypeError, FatalRuntimeError, YshRegex;

private enum NodeKind { literal, primitive, boundary, sequence, alternate, repeat, group, splice, charClass }

// GNU ERE has independent whole-buffer assertions even when REG_NEWLINE
// makes ^ and $ refer to lines. Preserve the original subject at nonzero pos.
private enum inputStart = "\\`";
private enum inputEnd = "\\'";

class EreError : YshError {
    this(string message) { super(message, 2); }
}

private class Node {
    NodeKind kind;
    string text;
    Node[] children;
    string name;
    string conversion;
    bool negated;
    bool bound;
    bool characterLiteral;
    bool unicodeCharacter;
    Value delegate(Value) conversionFunction;
    this(NodeKind kind, string text = "", Node[] children = null) {
        this.kind = kind;
        this.text = text;
        this.children = children;
    }
}

private string posixClass(string name) {
    switch (name) {
    case "alnum": case "alpha": case "blank": case "cntrl": case "digit":
    case "graph": case "lower": case "print": case "punct": case "space":
    case "upper": case "xdigit": return "[:" ~ name ~ ":]";
    case "d": return "[:digit:]";
    case "w": case "word": return "[:alpha:][:digit:]_";
    case "s": return "[:space:]";
    default: return "";
    }
}

/// The regex grammar builds an AST without looking up splices or compiling an
/// ERE. Lowering is deferred until an arm is reached, like expression patterns.
class Eggex : YshRegex {
    private Node root;
    private int flags;
    private string canonicalFlags;
    private bool ereDialect = true;
    private bool frozen;
    private bool lowered;
    private string cachedEre;
    private RegexMatch captures;
    private bool explicitBoundaries;
    private bool lineBoundaries;
    private size_t[] internalGroups;
    size_t endOffset;

    private this(Node root, int flags, size_t endOffset, string canonicalFlags = "", bool ereDialect = true) {
        this.root = root;
        this.flags = flags;
        this.endOffset = endOffset;
        this.canonicalFlags = canonicalFlags;
        this.ereDialect = ereDialect;
    }

    /// EvalEggex snapshots splices and conversion functions at evaluation,
    /// while ERE lowering remains lazy. Rebinding a splice cannot alter it.
    Eggex bind(Memory mem) {
        if (frozen) return this;
        auto result = new Eggex(bindNode(root, mem, false), flags, endOffset, canonicalFlags, ereDialect);
        result.frozen = true;
        return result;
    }

    private Node bindNode(Node node, Memory mem, bool characterClass) {
        if (node.kind == NodeKind.splice) {
            auto value = mem.get(node.text);
            if (value.kind == ValueKind.stringValue) {
                if (characterClass) foreach (ubyte ch; cast(const(ubyte)[])value.stringValue)
                    if (ch >= 128) throw new FatalRuntimeError("Use an unquoted character literal for non-ASCII bytes");
                return new Node(NodeKind.literal, value.stringValue);
            }
            if (!characterClass && value.kind == ValueKind.eggexValue) {
                auto splice = cast(Eggex)value.regexValue;
                if (splice is null) throw new YshTypeError("Eggex splice requires Eggex or Str");
                if (splice.ereDialect != ereDialect || splice.canonicalFlags != canonicalFlags)
                    throw new FatalRuntimeError("Spliced Eggex has different flags");
                return splice.root;
            }
            throw new YshTypeError(characterClass ? "Character class splice requires Str" : "Eggex splice requires Eggex or Str");
        }
        auto result = new Node(node.kind, node.text);
        result.name = node.name;
        result.conversion = node.conversion;
        result.negated = node.negated;
        result.bound = true;
        result.characterLiteral = node.characterLiteral;
        result.unicodeCharacter = node.unicodeCharacter;
        if (characterClass && node.kind == NodeKind.literal && !node.characterLiteral)
            foreach (ubyte ch; cast(const(ubyte)[])node.text)
                if (ch >= 128) throw new FatalRuntimeError("Use an unquoted character literal for non-ASCII bytes");
        if (node.conversion.length) result.conversionFunction = resolveCaptureConversion(node.conversion, mem);
        foreach (child; node.children) result.children ~= bindNode(child, mem, node.kind == NodeKind.charClass);
        return result;
    }

    private void inspectOperators(Node node) {
        if (node.kind == NodeKind.boundary) {
            explicitBoundaries = true;
            if (node.text == "⊢" || node.text == "⊣") lineBoundaries = true;
        }
        foreach (child; node.children) inspectOperators(child);
    }

    private int matchFlags() const {
        return flags | (lineBoundaries ? REG_NEWLINE : 0);
    }

    // ERE parentheses capture, including those needed only for precedence.
    // Remember their physical indices so named and numeric captures agree.
    private void hideGroup() {
        internalGroups ~= 1 + captures.names.length + internalGroups.length;
    }

    private void prepare() {
        assert(frozen);
        if (!lowered) {
            // A splice may introduce an operator after the outer pattern parsed.
            inspectOperators(root);
            version (CRuntime_Glibc) {} else {
                if (explicitBoundaries)
                    throw new EreError("Explicit Eggex boundaries require GNU regex support");
            }
            captures = new RegexMatch();
            internalGroups = null;
            cachedEre = lower(root, null, this);
            lowered = true;
        }
    }

    override string asEre() {
        prepare();
        if (explicitBoundaries)
            throw new YshTypeError("Explicit Eggex boundaries cannot be exported as a portable ERE");
        if (internalGroups.length)
            throw new YshTypeError("An ERE would expose extra capture groups for this Eggex");
        return cachedEre;
    }

    override RegexMatch search(string subject, long position = 0, bool leftMatch = false, bool useNotBol = true) {
        prepare();
        return searchEre(cachedEre, matchFlags(), subject, position, leftMatch, captures,
            useNotBol, explicitBoundaries, internalGroups);
    }

    override RegexMatch matchAffix(string subject, bool atEnd) {
        prepare();
        // Apply the boundary to the entire pattern. Looking at its final
        // byte mistakes an escaped dollar for an end assertion. The caller
        // only observes group zero and leaves the match register untouched.
        version (CRuntime_Glibc) {
            const anchor = atEnd ? inputEnd : inputStart;
        } else {
            const anchor = atEnd ? "$" : "^";
        }
        auto grouped = "(" ~ cachedEre ~ ")";
        auto match = searchEre(atEnd ? grouped ~ anchor : anchor ~ grouped, matchFlags(), subject);
        if (match is null) return null;
        if (atEnd ? match.ends[0] != subject.length : match.starts[0] != 0) return null;
        return match;
    }

    bool matches(Value subject, Memory mem) {
        if (subject.kind != ValueKind.stringValue)
            throw new YshTypeError("LHS of regex match must be a Str");
        mem.regexMatch = bind(mem).search(subject.stringValue);
        return mem.regexMatch !is null;
    }
}

RegexMatch searchEre(string ere, int flags, string subject, long position = 0,
        bool leftMatch = false, RegexMatch captures = null, bool useNotBol = true,
        bool wholeSubject = false, const(size_t)[] internalGroups = null) {
    if (ere.indexOf('\0') >= 0 || subject.indexOf('\0') >= 0)
        throw new YshError("POSIX regex matching cannot contain NUL bytes");
    if (position < 0) throw new YshError("Regex search position cannot be negative");
    if (position > subject.length) return null;
    const wrapped = leftMatch && !wholeSubject;
    if (wrapped) ere = "^(" ~ ere ~ ")";
    regex_t compiled;
    auto result = regcomp(&compiled, ere.toStringz(), REG_EXTENDED | flags);
    if (result != 0) regexError(result, &compiled);
    scope (exit) regfree(&compiled);
    auto matches = new regmatch_t[compiled.re_nsub + 1];
    if (wholeSubject) {
        version (CRuntime_Glibc) {
            import yshd.libc_patterns : REG_STARTEND;
            alias Offset = typeof(matches[0].rm_eo);
            if (subject.length > Offset.max) throw new EreError("Subject exceeds regex offset range");
            matches[0].rm_so = cast(Offset)position;
            matches[0].rm_eo = cast(Offset)subject.length;
            result = regexec(&compiled, subject.toStringz(), matches.length, matches.ptr, REG_STARTEND);
        } else throw new EreError("Explicit Eggex boundaries require GNU regex support");
    } else {
        result = regexec(&compiled, subject[position .. $].toStringz(), matches.length, matches.ptr,
            leftMatch || position == 0 || !useNotBol ? 0 : REG_NOTBOL);
    }
    if (result == reg_errcode_t._REG_NOMATCH) return null;
    if (result != 0) regexError(result, &compiled);
    if (leftMatch && matches[0].rm_so != (wholeSubject ? position : 0)) return null;
    auto state = new RegexMatch();
    state.subject = subject;
    if (captures !is null) {
        state.names = captures.names;
        state.conversions = captures.conversions;
    }
    const base = wholeSubject ? 0 : cast(ptrdiff_t)position;
    foreach (index, match; matches[wrapped ? 1 : 0 .. $]) {
        if (internalGroups.length && index == internalGroups[0]) {
            internalGroups = internalGroups[1 .. $];
            continue;
        }
        state.starts ~= match.rm_so == -1 ? -1 : base + match.rm_so;
        state.ends ~= match.rm_eo == -1 ? -1 : base + match.rm_eo;
    }
    return state;
}

private void regexError(int code, regex_t* compiled) {
    auto message = new char[regerror(code, compiled, null, 0)];
    regerror(code, compiled, message.ptr, message.length);
    throw new EreError("Invalid ERE: " ~ message[0 .. $ - 1].idup);
}

private string literalEre(string text) {
    string result;
    foreach (char ch; text) {
        if (".^$*+?{}[]\\|()".indexOf(ch) >= 0) result ~= '\\';
        result ~= ch;
    }
    return result;
}

private void checkClassCharacter(Node term) {
    foreach (ubyte ch; cast(const(ubyte)[])term.text) {
        if (ch == 0) throw new FatalRuntimeError("ERE can't express char code 0");
        if (ch >= 128 && !term.unicodeCharacter) throw new FatalRuntimeError("ERE can't express high bytes");
    }
}

private string lowerAtom(string atom, Eggex pattern) {
    if (!pattern.lineBoundaries || (pattern.flags & REG_NEWLINE)) return atom;
    // Enabling line boundaries alone must preserve the author's original
    // dot, class and legacy ^/$ semantics. Ask libc about ranges and locale.
    if (atom == "^") return inputStart;
    if (atom == "$") return inputEnd;
    if (atom == "." || (atom.startsWith("[^") && searchEre(atom, pattern.flags, "\n") !is null)) {
        pattern.hideGroup();
        return "(" ~ atom ~ "|\n)";
    }
    return atom;
}

private string lower(Node node, Memory mem, Eggex pattern) {
    auto state = pattern.captures;
    final switch (node.kind) {
    case NodeKind.literal: return literalEre(node.text);
    case NodeKind.primitive: return lowerAtom(node.text, pattern);
    case NodeKind.boundary:
        switch (node.text) {
        case "⊢": return "^";
        case "⊣": return "$";
        case "⟪": return inputStart;
        case "⟫": return inputEnd;
        default: assert(0, "Unknown Eggex boundary");
        }
    case NodeKind.sequence:
    case NodeKind.alternate:
        string result;
        foreach (index, child; node.children) {
            if (index && node.kind == NodeKind.alternate) result ~= "|";
            if (node.kind == NodeKind.sequence && child.kind == NodeKind.alternate) {
                // A spliced choice must stay inside its surrounding sequence.
                pattern.hideGroup();
                result ~= "(" ~ lower(child, mem, pattern) ~ ")";
            } else result ~= lower(child, mem, pattern);
        }
        return result;
    case NodeKind.repeat:
        auto child = node.children[0];
        if (child.kind == NodeKind.boundary) throw new YshTypeError("Cannot repeat an Eggex boundary");
        // ⋆ repeats the whole bound atom. A splice can even be another
        // repetition. A multibyte character must stay intact in byte locales.
        if (node.text == "⋆") {
            if ((child.kind == NodeKind.literal && child.text.length != 1) ||
                    child.kind == NodeKind.alternate || child.kind == NodeKind.sequence || child.kind == NodeKind.repeat) {
                pattern.hideGroup();
                return "(" ~ lower(child, mem, pattern) ~ ")*";
            }
            return lower(child, mem, pattern) ~ "*";
        }
        if (child.kind == NodeKind.literal && child.text.length > 1)
            throw new FatalRuntimeError("POSIX ERE repetition of a string needs () around it");
        if (child.kind == NodeKind.splice) {
            auto value = mem.get(child.text);
            if (value.kind == ValueKind.stringValue && value.stringValue.length > 1)
                throw new YshError("POSIX ERE repetition of a string needs () around it");
        }
        if (child.kind == NodeKind.alternate || child.kind == NodeKind.sequence || child.kind == NodeKind.repeat) {
            pattern.hideGroup();
            return "(" ~ lower(child, mem, pattern) ~ ")" ~ node.text;
        }
        return lower(child, mem, pattern) ~ node.text;
    case NodeKind.group:
        state.names ~= node.name;
        state.conversions ~= node.bound ? node.conversionFunction : node.conversion.length
            ? resolveCaptureConversion(node.conversion, mem) : null;
        return "(" ~ lower(node.children[0], mem, pattern) ~ ")";
    case NodeKind.splice:
        auto value = mem.get(node.text);
        if (value.kind != ValueKind.stringValue)
            throw new YshTypeError("Eggex splice requires Str (Eggex values are not translated yet)");
        return literalEre(value.stringValue);
    case NodeKind.charClass:
        string ordinary;
        bool rightBracket, backslash, caret, hyphen;
        foreach (term; node.children) {
            if (term.kind == NodeKind.primitive) {
                if (term.negated) throw new FatalRuntimeError("Classes cannot be negated within an ERE character class");
                ordinary ~= term.text;
            } else if (term.kind == NodeKind.sequence) {
                foreach (endpoint; term.children) {
                    checkClassCharacter(endpoint);
                    if (endpoint.text.indexOf(']') >= 0 || endpoint.text.indexOf('\\') >= 0 ||
                            endpoint.text.indexOf('^') >= 0 || endpoint.text.indexOf('-') >= 0)
                        throw new YshError("Special character cannot be an ERE range endpoint");
                }
                ordinary ~= term.children[0].text ~ "-" ~ term.children[1].text;
            } else {
                checkClassCharacter(term);
                auto text = term.text;
                if (term.kind == NodeKind.splice) {
                    auto value = mem.get(text);
                    if (value.kind != ValueKind.stringValue)
                        throw new YshTypeError("Character class splice requires Str");
                    text = value.stringValue;
                }
                foreach (char ch; text) {
                    switch (ch) {
                    case ']': rightBracket = true; break;
                    case '\\': backslash = true; break;
                    case '^': caret = true; break;
                    case '-': hyphen = true; break;
                    default: ordinary ~= ch; break;
                    }
                }
            }
        }
        return lowerAtom("[" ~ (node.negated ? "^" : "") ~ (rightBracket ? "]" : "") ~ ordinary ~
            (backslash ? "\\\\" : "") ~ (caret ? "^" : "") ~ (hyphen ? "-" : "") ~ "]", pattern);
    }
}

private class EggexParser {
    private Lexer lexer;
    private Token token;
    private string source;
    private bool retainSyntax;
    private SyntaxNode[Node] syntax;
    this(string source, ShellOptions options = null) { this.source = source; lexer = new Lexer(source, false, 0, true, options); advance(); }
    private void advance() {
        token = lexer.next();
        if (token.kind == TokenKind.charValue && !characterId(source[token.offset .. lexer.offset], true))
            throw new ParseError("Invalid Eggex escape at byte " ~ to!string(token.offset));
    }
    private void require(TokenKind kind) {
        if (token.kind != kind) throw new ParseError("Expected Eggex delimiter at byte " ~ to!string(token.offset));
        advance();
    }
    private bool isName() { return token.kind == TokenKind.name; }
    private string name() {
        if (!isName()) throw new ParseError("Expected name in Eggex");
        auto result = token.text;
        advance();
        return result;
    }

    private string decimalCount() {
        if (token.kind != TokenKind.integer) return "";
        auto result = token.text;
        foreach (char ch; result)
            if (ch < '0' || ch > '9') throw new ParseError("Eggex repeat count must be decimal digits");
        advance();
        return result;
    }

    Eggex parse(SyntaxNode* tree, SyntaxNode left) {
        retainSyntax = tree !is null;
        require(TokenKind.slash);
        auto root = regex();
        int flags;
        string[] names;
        bool ereDialect = true;
        string dialect;
        if (token.kind == TokenKind.semicolon) {
            advance();
            while (isName()) {
                auto flag = name();
                names ~= flag;
            }
            if (token.kind == TokenKind.semicolon) {
                advance();
                dialect = name();
                ereDialect = dialect == "ERE";
                // The reference accepts the preference syntactically; libc
                // still lowers to ERE. It is not a different matching engine.
            }
        }
        string canonicalFlags;
        if (ereDialect) {
            foreach (flag; names) {
                if (flag == "i" || flag == "reg_icase") { flags |= REG_ICASE; canonicalFlags ~= 'i'; }
                else if (flag == "reg_newline") { flags |= REG_NEWLINE; canonicalFlags ~= 'n'; }
                else throw new ParseError("Invalid regex flag " ~ flag);
            }
            auto normalized = cast(ubyte[])canonicalFlags.dup;
            sort(normalized);
            canonicalFlags = cast(string)normalized.idup;
        }
        if (token.kind != TokenKind.slash) throw new ParseError("Expected closing / in Eggex");
        if (retainSyntax) {
            *tree = null;
            if (auto node = syntax.get(root, null)) {
                if (left is null) left = SyntaxNode.token("Arith_Slash", "/");
                else left.trackIdentity = true;
                SyntaxNode[] flagsSyntax;
                foreach (flag; names)
                    flagsSyntax ~= SyntaxNode.record("EggexFlag", [
                        SyntaxField("negated", SyntaxNode.leaf("F")),
                        SyntaxField("flag", SyntaxNode.token("Expr_Name", flag)),
                    ]);
                auto fields = [SyntaxField("left", left), SyntaxField("regex", node),
                    SyntaxField("flags", SyntaxNode.array(flagsSyntax))];
                if (dialect.length) fields ~= SyntaxField("trans_pref", SyntaxNode.token("Expr_Name", dialect));
                if (ereDialect) fields ~= SyntaxField("canonical_flags", SyntaxNode.leaf(canonicalFlags));
                *tree = SyntaxNode.record("Eggex", fields);
            }
        }
        return new Eggex(root, flags, token.offset + 1, canonicalFlags, ereDialect);
    }

    // Retain source-only distinctions while parsing. Lowered Nodes conflate
    // several spellings and never carry display fields during evaluation.
    private Node recordSyntax(Node node, lazy SyntaxNode form) {
        if (retainSyntax) {
            if (auto result = form) syntax[node] = result;
        }
        return node;
    }

    private SyntaxNode syntaxChildren(string label, Node[] nodes) {
        SyntaxNode[] children;
        foreach (node; nodes) {
            auto child = syntax.get(node, null);
            if (child is null) return null;
            children ~= child;
        }
        return SyntaxNode.record(label, [SyntaxField("children", SyntaxNode.array(children))]);
    }

    private SyntaxNode syntaxRepeat(Node node, SyntaxNode op) {
        auto child = syntax.get(node, null);
        if (child is null) return null;
        return SyntaxNode.record("re.Repeat", [SyntaxField("child", child), SyntaxField("op", op)]);
    }

    private static SyntaxNode syntaxCount(string lower, string upper, bool comma) {
        if (!comma) return SyntaxNode.token("Expr_DecInt", lower);
        SyntaxField[] fields;
        if (lower.length) fields ~= SyntaxField("left", SyntaxNode.token("Expr_DecInt", lower));
        fields ~= [SyntaxField("lower", SyntaxNode.leaf(lower)), SyntaxField("upper", SyntaxNode.leaf(upper))];
        if (upper.length) fields ~= SyntaxField("right", SyntaxNode.token("Expr_DecInt", upper));
        return SyntaxNode.record("re_repeat.Range", fields);
    }

    private static SyntaxNode syntaxPrimitive(string spelling, string tokenId, string regexId) {
        return SyntaxNode.record("re.Primitive", [
            SyntaxField("blame_tok", SyntaxNode.token(tokenId, spelling)),
            SyntaxField("id", SyntaxNode.leaf(regexId)),
        ]);
    }

    private static SyntaxNode syntaxSplice(string spelling, string tokenId, string name, bool inClass = false) {
        return SyntaxNode.record(inClass ? "class_literal_term.Splice" : "re.Splice", [
            SyntaxField("name", SyntaxNode.token(tokenId, spelling)),
            SyntaxField("var_name", SyntaxNode.leaf(name)),
        ]);
    }

    private static SyntaxNode syntaxClassName(string name, bool negated) {
        const perl = name == "d" || name == "w" || name == "s" || name == "word";
        SyntaxField[] fields;
        if (negated) fields ~= SyntaxField("negated", SyntaxNode.token("Expr_Bang", "!"));
        fields ~= SyntaxField("name", SyntaxNode.leaf(name == "word" ? "w" : name));
        return SyntaxNode.record(perl ? "PerlClass" : "PosixClass", fields);
    }

    private SyntaxNode syntaxGroup(Node child, bool capture, string captureName = "", string conversion = "") {
        auto childSyntax = syntax.get(child, null);
        if (childSyntax is null) return null;
        auto fields = [SyntaxField("child", childSyntax)];
        if (captureName.length) fields ~= SyntaxField("name", SyntaxNode.token("Expr_Name", captureName));
        if (conversion.length) fields ~= SyntaxField("func_name", SyntaxNode.token("Expr_Name", conversion));
        return SyntaxNode.record(capture ? "re.Capture" : "re.Group", fields);
    }

    private static SyntaxNode syntaxQuoteStart(string raw) {
        bool prefixed = raw[0] != '\'';
        auto prefix = prefixed ? raw[0 .. 1] : "";
        bool triple = raw[prefix.length .. $].startsWith("'''");
        auto quotes = triple ? "'''" : "'";
        // Prefixes identify the different raw, Unicode and byte modes.
        auto mode = prefix == "r" ? "R" : prefix == "u" ? "U" : prefix == "b" ? "B" : "";
        return SyntaxNode.token("Left_" ~ mode ~ (triple ? "T" : "") ~ "SingleQuote", prefix ~ quotes);
    }

    private static SyntaxNode syntaxQuoted(string raw, string decoded) {
        if (raw[0] == '\'' && !raw.startsWith("'''")) return SyntaxNode.group("SQ", [SyntaxNode.leaf(decoded)]);
        return SyntaxNode.record("SingleQuoted", [
            SyntaxField("left", syntaxQuoteStart(raw)),
            SyntaxField("sval", SyntaxNode.leaf(decoded)),
            SyntaxField("right", SyntaxNode.token("Right_SingleQuote", "'")),
        ]);
    }

    private static SyntaxNode syntaxCharToken(string raw) {
        if (auto id = characterId(raw, true)) return SyntaxNode.token(id, raw);
        return null;
    }

    private static SyntaxNode syntaxLiteral(string raw, string decoded) {
        auto blame = syntaxCharToken(raw);
        if (blame is null) return null;
        return SyntaxNode.record("re.LiteralChars", [
            SyntaxField("blame_tok", blame),
            SyntaxField("s", SyntaxNode.leaf(decoded)),
        ]);
    }

    private static SyntaxNode syntaxCharCode(Token term, string raw) {
        auto text = term.text;
        const unicode = term.kind == TokenKind.charValue && bracedUnicode(raw);
        if (text.length != 1 && !unicode) return null;
        SyntaxNode blame;
        if (term.kind == TokenKind.charValue) blame = syntaxCharToken(raw);
        else if (term.kind == TokenKind.stringValue) blame = syntaxQuoteStart(raw);
        else blame = SyntaxNode.token(term.kind == TokenKind.integer ? "Expr_DecInt" : "Expr_Name", raw);
        if (blame is null) return null;
        const code = unicode ? cast(uint)text.byDchar.front : cast(uint)cast(ubyte)text[0];
        return SyntaxNode.record("CharCode", [
            SyntaxField("blame_tok", blame),
            SyntaxField("i", SyntaxNode.leaf(to!string(code))),
            SyntaxField("u_braced", SyntaxNode.leaf(unicode ? "T" : "F")),
        ]);
    }

    private static SyntaxNode syntaxCharRange(Token start, string startRaw, Token end, string endRaw) {
        auto first = syntaxCharCode(start, startRaw);
        auto last = syntaxCharCode(end, endRaw);
        if (first is null || last is null) return null;
        return SyntaxNode.record("CharRange", [SyntaxField("start", first), SyntaxField("end", last)]);
    }

    private SyntaxNode syntaxCharClass(Node node) {
        SyntaxNode[] terms;
        foreach (term; node.children) {
            auto result = syntax.get(term, null);
            if (result is null) return null;
            terms ~= result;
        }
        return SyntaxNode.record("re.CharClassLiteral", [
            SyntaxField("negated", SyntaxNode.leaf(node.negated ? "T" : "F")),
            SyntaxField("terms", SyntaxNode.array(terms)),
        ]);
    }

    private bool atomStart() {
        return token.kind == TokenKind.stringValue || token.kind == TokenKind.charValue ||
            (token.kind == TokenKind.eggexOperator && token.text != "⋆") ||
            token.kind == TokenKind.name || token.kind == TokenKind.percent ||
            token.kind == TokenKind.dot || token.kind == TokenKind.caret ||
            token.kind == TokenKind.dollar || token.kind == TokenKind.at ||
            token.kind == TokenKind.bang || token.kind == TokenKind.leftParen ||
            token.kind == TokenKind.leftBracket || token.kind == TokenKind.less;
    }

    private bool isSeparator() {
        return token.kind == TokenKind.pipe || token.kind == TokenKind.orKeyword;
    }

    private Node regex() {
        // One leading separator lets every alternative start alike. An
        // actual empty alternative needs an explicit atom such as ''.
        if (isSeparator()) advance();
        Node[] alternatives;
        alternatives ~= sequence();
        while (isSeparator()) {
            advance();
            alternatives ~= sequence();
        }
        if (alternatives.length == 1) return alternatives[0];
        return recordSyntax(new Node(NodeKind.alternate, "", alternatives), syntaxChildren("re.Alt", alternatives));
    }

    private Node sequence() {
        Node[] nodes;
        while (atomStart()) {
            // 'as' ends a capture's regex before its optional name.
            if (token.kind == TokenKind.name && token.text == "as") break;
            auto node = atom();
            const repeatKey = token.kind == TokenKind.eggexOperator && token.text == "⋆";
            if (node.kind == NodeKind.boundary && (repeatKey || token.kind == TokenKind.plus ||
                    token.kind == TokenKind.star || token.kind == TokenKind.question || token.kind == TokenKind.leftBrace))
                throw new ParseError("Cannot repeat an Eggex boundary");
            if (repeatKey || token.kind == TokenKind.plus || token.kind == TokenKind.star ||
                    token.kind == TokenKind.question) {
                auto spelling = token.text;
                auto id = repeatKey ? "Eggex_ZeroOrMore" : token.kind == TokenKind.plus ? "Arith_Plus" :
                    token.kind == TokenKind.star ? "Arith_Star" : "Arith_QMark";
                advance();
                node = recordSyntax(new Node(NodeKind.repeat, spelling, [node]),
                    syntaxRepeat(node, SyntaxNode.token(id, spelling)));
            } else if (token.kind == TokenKind.leftBrace) {
                advance();
                string lowerBound, upperBound;
                lowerBound = decimalCount();
                bool comma = token.kind == TokenKind.comma;
                if (comma) {
                    advance();
                    upperBound = decimalCount();
                }
                if (lowerBound.length == 0 && upperBound.length == 0)
                    throw new ParseError("Expected repeat count in Eggex");
                require(TokenKind.rightBrace);
                node = recordSyntax(new Node(NodeKind.repeat, "{" ~ lowerBound ~
                    (comma ? "," ~ upperBound : "") ~ "}", [node]),
                    syntaxRepeat(node, syntaxCount(lowerBound, upperBound, comma)));
            }
            nodes ~= node;
        }
        if (!nodes.length)
            throw new ParseError("Expected an Eggex alternative at pattern byte " ~ to!string(token.offset) ~
                ". Use '' to match the empty string.");
        if (nodes.length == 1) return nodes[0];
        return recordSyntax(new Node(NodeKind.sequence, "", nodes), syntaxChildren("re.Seq", nodes));
    }

    private Node atom() {
        auto kind = token.kind;
        auto text = token.text;
        const end = lexer.offset;
        auto raw = retainSyntax ? source[token.offset .. end] : "";
        advance();
        if (kind == TokenKind.stringValue)
            return recordSyntax(new Node(NodeKind.literal, text), syntaxQuoted(raw, text));
        if (kind == TokenKind.charValue)
            return recordSyntax(new Node(NodeKind.literal, text), syntaxLiteral(raw, text));
        if (kind == TokenKind.eggexOperator) {
            auto id = text == "⊢" ? "Eggex_LineStart" : text == "⊣" ? "Eggex_LineEnd" :
                text == "⟪" ? "Eggex_InputStart" : "Eggex_InputEnd";
            return recordSyntax(new Node(NodeKind.boundary, text), syntaxPrimitive(text, id, id));
        }
        if (kind == TokenKind.dot || kind == TokenKind.caret || kind == TokenKind.dollar) {
            auto tokenId = kind == TokenKind.dot ? "Expr_Dot" : kind == TokenKind.caret ? "Arith_Caret" : "Expr_Dollar";
            auto regexId = kind == TokenKind.dot ? "Eggex_Dot" : kind == TokenKind.caret ? "Eggex_Start" : "Eggex_End";
            return recordSyntax(new Node(NodeKind.primitive, text), syntaxPrimitive(text, tokenId, regexId));
        }
        if (kind == TokenKind.percent) {
            auto symbolOffset = token.offset;
            auto symbol = name();
            if (symbol != "start" && symbol != "end") throw new ParseError("Invalid Eggex symbol");
            const isStart = symbol == "start";
            return recordSyntax(new Node(NodeKind.primitive, isStart ? "^" : "$"),
                symbolOffset == end
                    ? syntaxPrimitive("%" ~ symbol, "Expr_Symbol", isStart ? "Eggex_Start" : "Eggex_End") : null);
        }
        if (kind == TokenKind.at) {
            auto variable = name();
            return recordSyntax(new Node(NodeKind.splice, variable), syntaxSplice("@", "Expr_At", variable));
        }
        if (kind == TokenKind.name) {
            if (text == "dot")
                return recordSyntax(new Node(NodeKind.primitive, "."), syntaxPrimitive(text, "Expr_Name", "Eggex_Dot"));
            auto cls = posixClass(text);
            if (cls.length)
                return recordSyntax(new Node(NodeKind.primitive, "[" ~ cls ~ "]"), syntaxClassName(text, false));
            if (text[0] >= 'A' && text[0] <= 'Z')
                return recordSyntax(new Node(NodeKind.splice, text), syntaxSplice(text, "Expr_Name", text));
            throw new ParseError("Not an Eggex character class: " ~ text);
        }
        if (kind == TokenKind.leftParen) {
            auto child = regex();
            require(TokenKind.rightParen);
            return recordSyntax(new Node(NodeKind.group, "", [child]), syntaxGroup(child, false));
        }
        if (kind == TokenKind.less) {
            if (name() != "capture") throw new ParseError("Expected capture in Eggex");
            auto group = new Node(NodeKind.group, "", [regex()]);
            if (isName() && token.text == "as") { advance(); group.name = name(); }
            if (token.kind == TokenKind.colon) { advance(); group.conversion = name(); }
            require(TokenKind.greater);
            return recordSyntax(group, syntaxGroup(group.children[0], true, group.name, group.conversion));
        }
        if (kind == TokenKind.leftBracket) return charClass(false);
        if (kind == TokenKind.bang) {
            if (token.kind == TokenKind.leftBracket) { advance(); return charClass(true); }
            auto spelling = name();
            auto cls = posixClass(spelling);
            if (cls.length == 0) throw new ParseError("Cannot negate this Eggex symbol");
            return recordSyntax(new Node(NodeKind.primitive, "[^" ~ cls ~ "]"), syntaxClassName(spelling, true));
        }
        throw new ParseError("Invalid Eggex atom");
    }

    private Node charClass(bool negated) {
        auto result = new Node(NodeKind.charClass);
        result.negated = negated;
        while (token.kind != TokenKind.rightBracket) {
            if (token.kind == TokenKind.at) {
                advance();
                auto variable = name();
                result.children ~= recordSyntax(new Node(NodeKind.splice, variable),
                    syntaxSplice(variable, "Expr_Name", variable, true));
                continue;
            }
            bool negate = token.kind == TokenKind.bang;
            if (negate) advance();
            auto kind = token.kind;
            auto text = token.text;
            auto tokenOffset = token.offset;
            auto first = token;
            auto firstRaw = retainSyntax ? source[tokenOffset .. lexer.offset] : "";
            if (kind != TokenKind.name && kind != TokenKind.integer &&
                    kind != TokenKind.stringValue && kind != TokenKind.charValue)
                throw new ParseError("Invalid Eggex character class term");
            advance();
            auto cls = kind == TokenKind.name && text.length > 1 ? posixClass(text) : "";
            if (cls.length) {
                auto term = new Node(NodeKind.primitive, cls);
                term.negated = negate;
                result.children ~= recordSyntax(term, syntaxClassName(text, negate));
                continue;
            }
            if (negate) throw new ParseError("Cannot negate a character");
            if (kind == TokenKind.integer && text.length != 1)
                throw new ParseError("Character class digit should be one digit");
            if (kind == TokenKind.name && text.length != 1)
                throw new ParseError("Not an Eggex character class: " ~ text);
            auto term = new Node(NodeKind.literal, text);
            term.characterLiteral = kind == TokenKind.charValue;
            term.unicodeCharacter = term.characterLiteral && bracedUnicode(source[tokenOffset .. $]);
            if (token.kind == TokenKind.minus) {
                if (text.byDchar.walkLength != 1) throw new ParseError("Range endpoint must be one character");
                advance();
                auto end = token;
                auto endRaw = retainSyntax ? source[end.offset .. lexer.offset] : "";
                if ((end.kind != TokenKind.name && end.kind != TokenKind.integer &&
                        end.kind != TokenKind.stringValue && end.kind != TokenKind.charValue) ||
                        end.text.byDchar.walkLength != 1)
                    throw new ParseError("Range endpoint must be one character");
                advance();
                auto endTerm = new Node(NodeKind.literal, end.text);
                endTerm.characterLiteral = end.kind == TokenKind.charValue;
                endTerm.unicodeCharacter = endTerm.characterLiteral && bracedUnicode(source[end.offset .. $]);
                term = recordSyntax(new Node(NodeKind.sequence, "", [term, endTerm]),
                    syntaxCharRange(first, firstRaw, end, endRaw));
            } else recordSyntax(term, kind == TokenKind.stringValue ? syntaxQuoted(firstRaw, text) :
                syntaxCharCode(first, firstRaw));
            result.children ~= term;
        }
        if (!result.children.length) throw new ParseError("Empty Eggex character class");
        advance();
        return recordSyntax(result, syntaxCharClass(result));
    }
}

Eggex parseEggex(string source, ShellOptions options = null) {
    return (new EggexParser(source, options)).parse(null, null);
}

package Eggex parseEggex(string source, ShellOptions options, SyntaxNode* syntax, SyntaxNode left = null) {
    return (new EggexParser(source, options)).parse(syntax, left);
}

unittest {
    import yshd.pretty : formatSyntaxTree;

    SyntaxNode tree;
    auto slash = SyntaxNode.token("Arith_Slash", "/");
    parseEggex(`/ dot* ('.cc' | '.h') ; reg_newline i /`, null, &tree, slash);
    assert(tree.fields[0].value is slash && slash.trackIdentity);
    assert(formatSyntaxTree(tree, 1024) ==
        `(Eggex left:<Arith_Slash /> regex:(re.Seq children:[(re.Repeat child:(re.Primitive blame_tok:<Expr_Name dot> id:Eggex_Dot) op:<Arith_Star "*">) (re.Group child:(re.Alt children:[(SQ .cc) (SQ .h)]))]) flags:[(EggexFlag negated:F flag:<Expr_Name reg_newline>) (EggexFlag negated:F flag:<Expr_Name i>)] canonical_flags:in)`);

    parseEggex(`/ [a-z word] {2,4} <capture @X %end as matched: Int> /`, null, &tree);
    auto rendered = formatSyntaxTree(tree, 1024);
    assert(rendered.indexOf(`(CharRange start:(CharCode blame_tok:<Expr_Name a> i:97 u_braced:F) end:(CharCode blame_tok:<Expr_Name z> i:122 u_braced:F)) (PerlClass name:w)`) >= 0);
    assert(rendered.indexOf(`op:(re_repeat.Range left:<Expr_DecInt 2> lower:2 upper:4 right:<Expr_DecInt 4>)`) >= 0);
    assert(rendered.indexOf(`(re.Capture child:(re.Seq children:[(re.Splice name:<Expr_At "@"> var_name:X) (re.Primitive blame_tok:<Expr_Symbol "%end"> id:Eggex_End)]) name:<Expr_Name matched> func_name:<Expr_Name Int>)`) >= 0);
}

module yshd.tilde;

import core.sys.posix.pwd : getpwnam, getpwuid, passwd;
import core.sys.posix.unistd : getuid;
import std.string : fromStringz, toStringz;

import yshd.state : Memory;
import yshd.value : FatalRuntimeError;

/// The literal byte class accepted after ~ in the reference shell lexer.
bool tildeUserByte(char ch) {
    return (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') ||
        (ch >= '0' && ch <= '9') || ch == '_' || ch == '.' || ch == '-' || ch >= 0x80;
}

/// A bare ~ consults shell configuration before looking up the current user.
/// A named ~user always comes from the account database.
string evaluateTilde(string user, Memory mem) {
    passwd* account;
    if (user.length) {
        mem.requireImpure("Account database lookups");
        account = getpwnam(user.toStringz());
    } else {
        bool defined;
        auto home = mem.promptHome(&defined);
        if (defined) return home;
        mem.requireImpure("Account database lookups");
        account = getpwuid(getuid());
    }

    if (account !is null && account.pw_dir !is null)
        return account.pw_dir.fromStringz().idup;
    if (mem.options.get("strict_tilde"))
        throw new FatalRuntimeError("Error expanding tilde (e.g. invalid user)");
    return "~" ~ user;
}

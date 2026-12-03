module yshd.job_terminal;

import core.stdc.errno : errno, EINTR;
import core.stdc.string : strerror;
import core.sys.posix.fcntl : open, fcntl, FD_CLOEXEC, F_SETFD, O_NOCTTY, O_NONBLOCK, O_RDWR;
import fcntlConstants = core.sys.posix.fcntl;
import core.sys.posix.signal : sigaction, sigaction_t, sigaddset, sigemptyset,
    sigprocmask, sigset_t, SIG_BLOCK, SIG_SETMASK, SIG_DFL, SIG_IGN, SIGQUIT,
    SIGTTIN, SIGTTOU, SIGTSTP;
import core.sys.posix.termios : termios, tcgetattr, tcsetattr, TCSANOW;
import core.sys.posix.unistd : close, getpgrp, getpid, isatty, setpgid, tcgetpgrp,
    tcsetpgrp;
import std.conv : to;

import yshd.value : YshError;

/// The main shell owns a separate descriptor for the controlling terminal.
/// Command redirections and Readline's temporary descriptors do not own it.
final class JobTerminal {
    private enum signals = [SIGTTOU, SIGTTIN, SIGTSTP, SIGQUIT];
    private enum hasAtomicCloexec = __traits(compiles, fcntlConstants.O_CLOEXEC);
    static if (hasAtomicCloexec) private enum cloexec = fcntlConstants.O_CLOEXEC;
    else private enum cloexec = 0;
    private int fd;
    private immutable int shellPid;
    private immutable int originalGroup;
    immutable int shellGroup;
    private termios originalModes;
    private sigaction_t[signals.length] originalActions;
    private size_t installedActions;

    private this(int fd, int shellPid, int originalGroup, termios originalModes) {
        this.fd = fd;
        this.shellPid = shellPid;
        this.originalGroup = originalGroup;
        this.shellGroup = shellPid;
        this.originalModes = originalModes;
    }

    private int setForeground(int group) nothrow {
        sigset_t blocked, previous;
        sigemptyset(&blocked);
        sigaddset(&blocked, SIGTTOU);
        if (sigprocmask(SIG_BLOCK, &blocked, &previous) < 0) return -1;
        int result;
        do { result = tcsetpgrp(fd, group); } while (result < 0 && errno == EINTR);
        auto failure = errno;
        sigprocmask(SIG_SETMASK, &previous, null);
        errno = failure;
        return result;
    }

    private void restoreSignals() nothrow {
        while (installedActions) {
            --installedActions;
            sigaction(signals[installedActions], &originalActions[installedActions], null);
        }
    }

    static JobTerminal acquire(int inputFd, int errorFd) {
        if (!isatty(inputFd) || !isatty(errorFd)) return null;
        auto originalGroup = getpgrp();
        if (tcgetpgrp(inputFd) != originalGroup) return null;
        auto fd = open("/dev/tty", O_RDWR | O_NOCTTY | O_NONBLOCK | cloexec);
        if (fd < 0) return null;
        bool acquired;
        scope (exit) if (!acquired) close(fd);
        static if (!hasAtomicCloexec) {
            if (fcntl(fd, F_SETFD, FD_CLOEXEC) < 0) return null;
        }

        termios modes;
        if (tcgetpgrp(fd) != originalGroup || tcgetattr(fd, &modes) < 0) return null;
        auto terminal = new JobTerminal(fd, getpid(), originalGroup, modes);
        scope (exit) if (!acquired) terminal.restoreSignals();

        sigaction_t ignored;
        sigemptyset(&ignored.sa_mask);
        ignored.sa_handler = SIG_IGN;
        foreach (index, number; signals) {
            if (sigaction(number, &ignored, &terminal.originalActions[index]) < 0) return null;
            ++terminal.installedActions;
        }
        bool changedGroup = terminal.shellGroup != originalGroup;
        if (changedGroup && setpgid(0, terminal.shellGroup) < 0) return null;
        if (terminal.setForeground(terminal.shellGroup) < 0) {
            if (changedGroup && setpgid(0, originalGroup) < 0)
                throw new YshError("cannot restore shell process group: " ~ to!string(strerror(errno)), 2);
            return null;
        }

        acquired = true;
        return terminal;
    }

    void giveTo(int group) {
        assert(fd >= 0 && getpid() == shellPid);
        if (setForeground(group) < 0)
            throw new YshError("cannot give terminal to job: " ~ to!string(strerror(errno)), 2);
    }

    void reclaim(int pipelineGroup = 0) nothrow {
        if (fd >= 0 && getpid() == shellPid && (!pipelineGroup || setForeground(pipelineGroup) < 0))
            setForeground(shellGroup);
    }

    /// Replacements remain in the foreground. Use this only on shell return.
    void restoreForExit() nothrow {
        if (fd < 0 || getpid() != shellPid) return;
        // When returning to a parent process group, leave its terminal as we
        // found it. Within a session-leading shell, successful stty commands
        // can intentionally change the device's modes.
        if (originalGroup != shellGroup) tcsetattr(fd, TCSANOW, &originalModes);
        setForeground(originalGroup);
        restoreSignals();
        close(fd);
        fd = -1;
    }

    /// Called in a forked child. Pipeline children keep SIGTSTP ignored
    /// because the shell runs the final stage itself under lastpipe.
    void prepareChild(bool standalone = true) nothrow {
        assert(getpid() != shellPid);
        if (fd < 0) return;
        close(fd);
        fd = -1;

        sigaction_t action;
        sigemptyset(&action.sa_mask);
        action.sa_handler = SIG_DFL;
        foreach (number; signals)
            if (standalone || number != SIGTSTP) sigaction(number, &action, null);
    }
}

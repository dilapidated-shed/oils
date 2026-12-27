module yshd.process;

import std.format : format;
import std.process : Pipe, pipe;
import std.stdio : File;
import std.string : indexOf, replace, split, toStringz;
import std.conv : to;
import std.exception : ErrnoException;

import yshd.state : Memory, ReturnMode;
import yshd.func_proc : ProcReturn;
import yshd.value : FatalRuntimeError, InterpreterFailure, YshError, YshDict;
import yshd.program : ShellExit, Errexit, LoopControl;
import yshd.trace : TraceScope, TraceProcessKind;
import yshd.jobs : Job, JobTable, ChildState, ForegroundChild, HereInputWriter;
import yshd.job_terminal : JobTerminal;

version (Posix) {
    import core.stdc.errno : errno, EINTR, EACCES, ENOENT, ENOTDIR, ENOEXEC, EPERM, ESRCH, EIO, EPIPE;
    import core.stdc.string : strerror;
    import core.sys.posix.sys.wait : WIFSIGNALED, WTERMSIG;
    import core.sys.posix.sys.stat : fstat;
    import core.sys.posix.unistd : fork, _exit, execve, dup2, close, read, write, setpgid,
        sysconf, _SC_OPEN_MAX, getpid;
    import core.sys.posix.unistd : openPipe = pipe;
    import core.sys.posix.poll : poll, pollfd, POLLIN;
    import core.sys.posix.fcntl : fcntl, F_DUPFD;
    import core.sys.posix.signal : sigaction, sigaction_t, signal, SIGPIPE, SIG_DFL, SIG_IGN,
        kill, SIGINT, SIGTERM, SIGKILL;
}

private void closeDescriptorsFrom(int first) {
    version (linux) {
        import core.sys.linux.unistd : closefrom;
        closefrom(first);
    } else {
        auto limit = sysconf(_SC_OPEN_MAX);
        for (int descriptor = first; descriptor < limit; ++descriptor) close(descriptor);
    }
}

private int writeHereInput(int descriptor, string body) {
    while (body.length) {
        auto count = write(descriptor, body.ptr, body.length);
        if (count < 0 && errno == EINTR) continue;
        if (count <= 0) return count < 0 ? errno : EIO;
        body = body[count .. $];
    }
    return 0;
}

/// Grease uses an inline pipe write up to 4096 bytes and forks a producer for
/// larger input. The reader is owned by the command's redirection bindings.
package File openHereInput(string body, Memory mem, out HereInputWriter writer) {
    int[2] endpoints;
    if (openPipe(endpoints) < 0) throw new ErrnoException("here input pipe", errno);
    scope (exit) foreach (descriptor; endpoints) if (descriptor >= 0) close(descriptor);
    File reader;
    reader.fdopen(endpoints[0], "r");
    endpoints[0] = -1;
    if (body.length <= 4096) {
        auto failure = writeHereInput(endpoints[1], body);
        if (failure) throw new ErrnoException("write here input", failure);
        return reader;
    }

    if (fstat(reader.fileno(), &writer.pipeIdentity) < 0)
        throw new ErrnoException("stat here input pipe", errno);
    auto pid = fork();
    if (pid < 0) throw new ErrnoException("fork here input writer", errno);
    if (pid == 0) {
        // Discard inherited readers, including any from earlier redirects.
        // Otherwise a writer can block on a full pipe after the command exits.
        int output;
        do { output = dup2(endpoints[1], 0); }
        while (output < 0 && errno == EINTR);
        if (output < 0) _exit(2);
        closeDescriptorsFrom(1);
        sigaction_t inherited;
        if (sigaction(SIGINT, null, &inherited) == 0 && inherited.sa_handler != SIG_IGN)
            signal(SIGINT, SIG_DFL);
        signal(SIGPIPE, SIG_IGN);
        auto failure = writeHereInput(0, body);
        _exit(failure == 0 || failure == EPIPE ? 0 : 2);
    }
    writer.child = mem.jobs.registerForeground(pid, true);
    writer.previousBackgroundPid = mem.lastBackgroundPid;
    return reader;
}

/// Restore temporary descriptors before this call. Readers retained by exec,
/// a named descriptor, or a background child may consume the input later.
package void finishHereInputs(HereInputWriter[] writers, Memory mem) {
    if (!writers.length) return;
    scope (failure) foreach (writer; writers)
        if (writer.child !is null) mem.jobs.deferHereInput(writer);
    foreach (ref writer; writers) {
        if (writer.hasPotentialReader(mem))
            mem.jobs.deferHereInput(writer);
        else
            mem.jobs.waitForeground(writer.child, mem);
        writer.child = null;
    }
}

void reportChildSignal(int rawStatus, Memory mem) {
    if (mem is null || !WIFSIGNALED(rawStatus)) return;
    auto number = WTERMSIG(rawStatus);
    if (number == SIGINT) mem.outputFile.writeln();
    else {
        import yshd.libc_patterns : strsignal;
        auto message = strsignal(number);
        if (message !is null) mem.errorFile.writeln(to!string(message));
    }
}

/// The subprogram owns copied shell state, not the parent's job list or traps.
/// Root $$ remains the original shell PID, independently of the OS child PID.
private void prepareSubProgram(Memory mem, bool separateGroup = false) {
    mem.trace.newProcess(getpid());
    if (mem.crashDump !is null) mem.crashDump.reset();
    auto terminal = mem.jobs.terminal;
    mem.jobs = mem.jobs.forSubprogram();
    mem.traps.clearForSubProgram(mem.options.get("errtrace"));
    if (terminal !is null) terminal.prepareChild(separateGroup);
    mem.foregroundPipelineGroup = 0;
    mem.returnMode = ReturnMode.shell;
    mem.canReplaceProcess = true;
}

struct ForegroundLaunch {
    Pipe ready;
    Pipe start;

    static ForegroundLaunch open() { return ForegroundLaunch(pipe(), pipe()); }

    void close() {
        ready.close();
        start.close();
    }
}

private void awaitForegroundLaunch(ref ForegroundLaunch gate) {
    gate.ready.readEnd.close();
    gate.start.writeEnd.close();
    immutable char ready = '1';
    long count;
    do { count = write(gate.ready.writeEnd.fileno(), &ready, 1); }
    while (count < 0 && errno == EINTR);
    gate.ready.writeEnd.close();
    if (count != 1) _exit(126);
    char start;
    do { count = read(gate.start.readEnd.fileno(), &start, 1); }
    while (count < 0 && errno == EINTR);
    gate.start.readEnd.close();
    if (count != 1 || start != '1') _exit(126);
}

// Gated children cannot exec until the parent assigns their process group.
private int setForegroundGroup(int pid, int group, bool allowVanishedGroup = false) {
    if (!group) group = pid;
    if (setpgid(pid, group) == 0) return group;
    auto failure = errno;
    // An in-shell final stage may reap every producer before it forks.
    if (allowVanishedGroup && failure == EPERM && kill(-group, 0) < 0 && errno == ESRCH) {
        if (setpgid(pid, pid) == 0) return pid;
        failure = errno;
    }
    throw new YshError("cannot set the foreground process group: " ~ to!string(strerror(failure)), 2);
}

private void waitForegroundReady(ref ForegroundLaunch gate, size_t children, Memory mem) {
    gate.ready.writeEnd.close();
    // The child must have reset its inherited shell signal handlers before
    // the terminal starts sending keyboard signals to the new group.
    foreach (_; 0 .. children) {
        char ready;
        while (true) {
            auto count = read(gate.ready.readEnd.fileno(), &ready, 1);
            if (count == 1 && ready == '1') break;
            if (count < 0 && errno == EINTR) mem.traps.runPending(mem);
            else throw new YshError("foreground process did not initialize", 2);
        }
    }
    gate.ready.readEnd.close();
}

private void releaseForeground(ref ForegroundLaunch gate, size_t children) {
    // Keep the parent's read end open until after the release. If the child
    // has already exited, the one-byte write cannot signal SIGPIPE.
    foreach (_; 0 .. children) {
        immutable char ready = '1';
        long count;
        do { count = write(gate.start.writeEnd.fileno(), &ready, 1); }
        while (count < 0 && errno == EINTR);
        if (count != 1) throw new YshError("cannot release foreground process", 2);
    }
    gate.close();
}

private void startForegroundPipelineMembers(ref ForegroundLaunch gate,
        ForegroundChild[] children, Memory mem, TraceProcessKind kind, string[] argv = []) {
    waitForegroundReady(gate, children.length, mem);
    // PS4 can reap the former group while expanding a command substitution.
    foreach (child; children) mem.trace.processStart(child.pid, kind, argv, mem);
    foreach (child; children)
        mem.foregroundPipelineGroup = setForegroundGroup(child.pid, mem.foregroundPipelineGroup, true);
    mem.jobs.terminal.giveTo(mem.foregroundPipelineGroup);
    releaseForeground(gate, children.length);
}

private int startControlledForeground(Job job, Memory mem, ref ForegroundLaunch gate,
        TraceProcessKind traceKind, string[] argv = []) {
    bool released;
    scope (exit) if (!released) {
        scope (exit) mem.jobs.terminal.reclaim();
        scope (exit) mem.jobs.discard(job);
        foreach (index, pid; job.pids)
            if (job.states[index] != ChildState.done) kill(pid, SIGKILL);
        gate.close();
        mem.jobs.waitFor(job, mem, false);
    }
    foreach (pid; job.pids) setForegroundGroup(pid, job.group);
    waitForegroundReady(gate, job.pids.length, mem);
    foreach (pid; job.pids) mem.trace.processStart(pid, traceKind, argv, mem);
    mem.jobs.terminal.giveTo(job.group);
    releaseForeground(gate, job.pids.length);
    released = true;
    return mem.jobs.waitControlledForeground(job, mem);
}

private int evaluateChild(string source, Memory mem,
        int delegate(string, Memory) executeStage) {
    int status;
    try { status = executeStage(source, mem); }
    catch (ShellExit control) { status = control.status; }
    catch (ProcReturn control) { status = control.status; }
    catch (LoopControl control) { control.reportProcessBoundary(mem); status = 1; }
    catch (InterpreterFailure error) { mem.errorFile.writeln("ysh-d: internal interpreter failure: ", error.msg); status = 1; }
    catch (YshError error) {
        import yshd.source_report : reportSourceError;
        reportSourceError(mem, error);
        status = error.status;
    }
    catch (ErrnoException error) { mem.diagnostic("ysh-d: I/O error (main): " ~ error.msg); status = 2; }
    catch (Throwable error) { mem.errorFile.writeln("ysh-d: ", error.msg); status = 3; }
    mem.outputFile.flush();
    mem.errorFile.flush();
    mem.trace.writeProcessMetrics(mem);
    if (mem.crashDump !is null) mem.crashDump.write(mem, status);
    return status;
}

/// A command keeps the paths created during expansion alive until dispatch
/// and redirection cleanup are complete. Then it closes every parent end
/// before waiting for any of the children.
class ProcessSubstitutionScope {
    private struct Entry {
        int descriptor;
        ForegroundChild child;
    }

    private Memory mem;
    private ProcessSubstitutionScope parent;
    private JobTable jobs;
    private Entry[] entries;
    private bool finished;

    this(Memory mem) {
        this.mem = mem;
        parent = mem.processSubstitutions;
        jobs = mem.jobs;
        mem.processSubstitutions = this;
    }

    bool hasChildren() { return entries.length != 0; }

    private bool needsWaiter(JobTable owner) {
        return (jobs is owner && hasChildren()) || (parent !is null && parent.needsWaiter(owner));
    }

    private void copyDescriptors(ref int[int] bindings) {
        foreach (entry; entries)
            if (!(entry.descriptor in bindings)) bindings[entry.descriptor] = entry.descriptor;
        if (parent !is null) parent.copyDescriptors(bindings);
    }

    private bool ownsPipe(File stream) {
        import core.sys.posix.sys.stat : fstat, stat_t;
        stat_t selected;
        if (fstat(stream.fileno(), &selected) < 0) return false;
        for (auto scope_ = this; scope_ !is null; scope_ = scope_.parent) {
            foreach (entry; scope_.entries) {
                stat_t endpoint;
                if (fstat(entry.descriptor, &endpoint) == 0 &&
                        selected.st_dev == endpoint.st_dev && selected.st_ino == endpoint.st_ino)
                    return true;
            }
        }
        return false;
    }

    string start(string source, bool readsFromSubstitution,
            int delegate(string, Memory) executeStage) {
        mem.requireImpure("Process subs");
        assert(!finished && mem.processSubstitutions is this);
        if (!mem.options.get("_allow_process_sub"))
            throw new FatalRuntimeError("Process subs not allowed here because status wouldn't be checked (strict_errexit)");

        version (Posix) {
            int[2] endpoints;
            if (openPipe(endpoints) < 0) throw new ErrnoException("process substitution pipe", errno);
            scope (exit) foreach (descriptor; endpoints) if (descriptor >= 0) close(descriptor);
            // The generated paths must survive redirection of standard streams.
            foreach (ref descriptor; endpoints) if (descriptor < 3) {
                auto replacement = fcntl(descriptor, F_DUPFD, 3);
                if (replacement < 0) throw new ErrnoException("process substitution descriptor", errno);
                close(descriptor);
                descriptor = replacement;
            }

            auto output = mem.descriptorFile(1);
            auto errors = mem.descriptorFile(2);
            if (output.isOpen) output.flush();
            if (errors.isOpen) errors.flush();
            auto shellIndex = readsFromSubstitution ? 0 : 1;
            auto childIndex = 1 - shellIndex;
            bool controlled = jobs.terminal !is null;
            auto child = fork();
            if (child < 0) throw new ErrnoException("fork failed for process substitution", errno);
            if (child == 0) {
                close(endpoints[shellIndex]);
                // Prior expansions can pass their paths into this child.
                // The fork is before this entry is added, so the child never
                // keeps a parent copy of its own endpoint or of a later one.
                signal(SIGPIPE, SIG_DFL);
                if (controlled && setpgid(0, 0) < 0) _exit(126);
                prepareSubProgram(mem, controlled);
                const target = readsFromSubstitution ? 1 : 0;
                File stream;
                try {
                    // /dev/fd/0 and /dev/fd/1 address the OS descriptors directly.
                    // Keep the File on the original endpoint so it owns a separate descriptor.
                    int redirected;
                    do { redirected = dup2(endpoints[childIndex], target); }
                    while (redirected < 0 && errno == EINTR);
                    if (redirected < 0)
                        throw new ErrnoException("process substitution descriptor", errno);
                    stream.fdopen(endpoints[childIndex], readsFromSubstitution ? "w" : "r");
                } catch (ErrnoException error) {
                    mem.diagnostic("ysh-d: " ~ error.msg);
                    _exit(2);
                }
                mem.bindDescriptor(target, stream);
                _exit(evaluateChild(source, mem, executeStage));
            }

            close(endpoints[childIndex]);
            endpoints[childIndex] = -1;
            auto descriptor = endpoints[shellIndex];
            entries ~= Entry(descriptor, jobs.registerForeground(child));
            endpoints[shellIndex] = -1;
            mem.trace.processStart(child, TraceProcessKind.processSub, [], mem);
            return "/dev/fd/" ~ to!string(descriptor);
        } else {
            throw new YshError("process substitutions require POSIX process support");
        }
    }

    int[] finish() {
        if (finished) return null;
        assert(mem.processSubstitutions is this);
        finished = true;
        mem.processSubstitutions = parent;
        foreach (entry; entries) close(entry.descriptor);
        scope (failure) foreach (entry; entries) if (!entry.child.done) {
            // A trap can interrupt the ordinary wait. Reap the other children
            // before propagating that failure to the command owner.
            try { jobs.waitForeground(entry.child); }
            catch (YshError error) {}
        }
        int[] statuses;
        foreach (entry; entries) statuses ~= jobs.waitForeground(entry.child, mem);
        entries = null;
        return statuses;
    }
}

/// A named redirection owns a high descriptor after the command finishes.
package int bindNamedDescriptor(File stream, string name, Memory mem) {
    import core.sys.posix.fcntl : F_GETFL, O_ACCMODE, O_RDONLY, O_WRONLY;
    import yshd.value : UsageError, Value;
    if (mem.processSubstitutions !is null && mem.processSubstitutions.ownsPipe(stream))
        throw new UsageError("a named descriptor cannot retain a process substitution");
    const flags = fcntl(stream.fileno(), F_GETFL);
    if (flags < 0) throw new ErrnoException("named redirection descriptor", errno);
    int minimum = 100;
    int descriptor;
    for (;;) {
        do { descriptor = fcntl(stream.fileno(), F_DUPFD, minimum); }
        while (descriptor < 0 && errno == EINTR);
        if (descriptor < 0) throw new ErrnoException("named redirection descriptor", errno);
        if (!mem.descriptorFile(descriptor).isOpen) break;
        close(descriptor);
        minimum = descriptor + 1;
    }
    File binding;
    try {
        binding.fdopen(descriptor, (flags & O_ACCMODE) == O_RDONLY ? "r" :
            (flags & O_ACCMODE) == O_WRONLY ? "w" : "r+");
    } catch (ErrnoException error) {
        close(descriptor);
        throw error;
    }
    mem.setShellVar(name, Value.str(to!string(descriptor)));
    mem.bindDescriptor(descriptor, binding);
    return descriptor;
}

private int[int] descriptorsForExec(Memory mem) {
    auto bindings = mem.extraDescriptors;
    if (mem.processSubstitutions !is null) mem.processSubstitutions.copyDescriptors(bindings);
    return bindings;
}

/// Background pipelines launch every stage as a direct child of this shell.
/// The job's public wait PID is its last stage, not an intermediate evaluator.
int runSourceJob(string[] stages, Memory mem,
        int delegate(string, Memory) executeStage, bool background) {
    mem.requireImpure(background ? "Background jobs" : "Subshells");
    if (!stages.length) throw new YshError("job needs a command");
    auto links = new Pipe[stages.length - 1];
    foreach (ref link; links) link = pipe();
    int[] children;
    ForegroundChild[] pipelineChildren;
    string[] descriptions;
    int group;
    bool started;
    auto controlled = mem.jobs.terminal !is null && !background;
    auto joinsPipeline = controlled && mem.foregroundPipelineGroup != 0;
    bool released;
    ForegroundLaunch gate;
    if (controlled) gate = ForegroundLaunch.open();
    scope (exit) if (controlled) gate.close();
    mem.outputFile.flush();
    mem.errorFile.flush();
    scope (exit) {
        foreach (ref link; links) link.close();
        if (joinsPipeline) {
            if (!released) {
                foreach (child; pipelineChildren) if (!child.done) kill(child.pid, SIGKILL);
                gate.close();
            }
            foreach (child; pipelineChildren) if (!child.done) mem.jobs.waitForeground(child);
        } else if (!started) foreach (child; children) {
            kill(child, SIGTERM);
            mem.jobs.waitForeground(mem.jobs.registerForeground(child));
        }
    }
    foreach (index, stage; stages) {
        auto child = fork();
        if (child < 0) throw new YshError("fork failed for job: " ~ to!string(strerror(errno)), 2);
        if (child == 0) {
            try {
                if (!controlled && mem.jobs.controlEnabled && background) setpgid(0, group);
                signal(SIGPIPE, SIG_DFL);
                prepareSubProgram(mem, (controlled && !joinsPipeline) || background);
                if (controlled) awaitForegroundLaunch(gate);
                if (index) mem.inputFile = links[index - 1].readEnd;
                if (index + 1 < stages.length) mem.outputFile = links[index].writeEnd;
                foreach (i, ref link; links) {
                    if (!index || i != index - 1) link.readEnd.close();
                    if (index + 1 == stages.length || i != index) link.writeEnd.close();
                }
                _exit(evaluateChild(stage, mem, executeStage));
            } catch (Throwable error) {
                mem.errorFile.writeln("ysh-d: child setup: ", error.msg);
                mem.errorFile.flush();
                _exit(2);
            }
        }
        if (joinsPipeline) {
            pipelineChildren ~= mem.jobs.registerForeground(child);
            continue;
        }
        if (controlled || (mem.jobs.controlEnabled && background)) {
            if (!group) group = child;
            // Both sides set the group, closing the parent/exec race.
            if (!controlled) setpgid(child, group);
        }
        children ~= child;
        descriptions ~= "Simple";
    }
    foreach (ref link; links) link.close();
    if (joinsPipeline) {
        startForegroundPipelineMembers(gate, pipelineChildren, mem, TraceProcessKind.forkWait);
        released = true;
        int status;
        foreach (child; pipelineChildren)
            status = mem.jobs.waitForeground(child, mem, mem.foregroundPipelineGroup);
        return status;
    }
    auto job = mem.jobs.add(children, group, background, descriptions);
    started = true;
    if (controlled) return startControlledForeground(job, mem, gate, TraceProcessKind.forkWait);
    // PS4 expansion can wait on its own command substitution.
    foreach (child; children)
        mem.trace.processStart(child, stages.length > 1 ? TraceProcessKind.pipelinePart :
            background ? TraceProcessKind.fork : TraceProcessKind.forkWait, [], mem);
    if (background) {
        mem.lastBackgroundPid = job.pidForWait();
        if (mem.options.get("interactive"))
            mem.errorFile.writef("[%%%d] PID %d Started\n", job.id, job.pidForWait());
        return 0;
    }
    return mem.jobs.waitFor(job, mem, false);
}

/// Launch all producer stages before running the final stage in the current
/// interpreter, matching YSH's last-stage variable binding. Real pipes provide
/// streaming and backpressure. Each producer gets process-isolated shell state.
int runSourcePipeline(string[] stages, Memory mem,
        int delegate(string, Memory) executeStage, bool externalTail = false) {
    if (stages.length == 0) throw new YshError("pipeline needs a command");
    if (stages.length == 1) return executeStage(stages[0], mem);
    mem.requireImpure("Pipelines");
    auto traceScope = TraceScope(mem, "pipeline");
    ++mem.errTrapSuppression;
    scope (exit) --mem.errTrapSuppression;
    version (Posix) {
        auto terminal = mem.jobs.terminal;
        auto ownsTerminal = terminal !is null && !mem.foregroundPipelineGroup;
        const allowStop = ownsTerminal && externalTail;
        Job pipeline;
        scope (exit) if (ownsTerminal) {
            mem.foregroundPipelineGroup = 0;
            terminal.reclaim();
        }
        auto links = new Pipe[stages.length - 1];
        ForegroundChild[] children;
        int[] statuses = new int[stages.length];
        auto originalInput = mem.inputFile;
        scope (exit) mem.inputFile = originalInput;
        mem.outputFile.flush();
        mem.errorFile.flush();
        ForegroundLaunch gate;
        bool released;
        scope (exit) {
            foreach (ref link; links) link.close();
            if (terminal !is null && !released) {
                foreach (child; children) if (!child.done) kill(child.pid, SIGKILL);
                gate.close();
            }
            // Also reap producers when the final command exits or throws.
            if (pipeline is null) {
                foreach (child; children) if (!child.done) mem.jobs.waitForeground(child);
            } else {
                mem.jobs.pendingPipeline = null;
                if (!pipeline.visible && !pipeline.done()) {
                    // The last stage threw during expansion or dispatch.
                    // No caller remains to resume a stopped producer.
                    foreach (index, pid; pipeline.pids)
                        if (pipeline.states[index] != ChildState.done) kill(pid, SIGKILL);
                    mem.jobs.waitFor(pipeline, mem, false);
                }
                if (!pipeline.visible) mem.jobs.discard(pipeline);
            }
        }
        foreach (ref link; links) link = pipe();
        if (terminal !is null) gate = ForegroundLaunch.open();
        foreach (index; 0 .. stages.length - 1) {
            auto child = fork();
            if (child < 0) throw new YshError("fork failed for pipeline stage");
            if (child == 0) {
                signal(SIGPIPE, SIG_DFL);
                prepareSubProgram(mem, allowStop);
                if (terminal !is null) awaitForegroundLaunch(gate);
                if (index > 0) mem.inputFile = links[index - 1].readEnd;
                mem.outputFile = links[index].writeEnd;
                foreach (linkIndex, ref link; links) {
                    if (index == 0 || linkIndex != index - 1) link.readEnd.close();
                    if (linkIndex != index) link.writeEnd.close();
                }
                _exit(evaluateChild(stages[index], mem, executeStage));
            }
            children ~= mem.jobs.registerForeground(child);
            if (terminal is null) mem.trace.processStart(child, TraceProcessKind.pipelinePart, [], mem);
        }
        if (terminal !is null) {
            startForegroundPipelineMembers(gate, children, mem, TraceProcessKind.pipelinePart);
            released = true;
            if (allowStop) {
                pipeline = mem.jobs.add([], mem.foregroundPipelineGroup, false, []);
                mem.jobs.appendPipelineChildren(pipeline, children);
                mem.jobs.pendingPipeline = pipeline;
            }
        }
        foreach (index, ref link; links) {
            link.writeEnd.close();
            if (index + 1 < links.length) link.readEnd.close();
        }
        mem.inputFile = links[$ - 1].readEnd;
        try {
            statuses[$ - 1] = executeStage(stages[$ - 1], mem);
        } catch (Errexit failed) {
            // A stage still stops within a compound command under errexit.
            // Only its terminal status is deferred to the pipeline owner.
            // Explicit exit/return remain control flow in the current shell.
            statuses[$ - 1] = failed.status;
        } catch (ShellExit control) {
            if (control.status == 130 && mem.foregroundPipelineGroup)
                kill(-mem.foregroundPipelineGroup, SIGINT);
            throw control;
        }
        mem.inputFile = originalInput;
        links[$ - 1].readEnd.close();
        if (pipeline !is null) {
            mem.jobs.pendingPipeline = null;
            mem.foregroundPipelineGroup = 0;
            auto result = mem.jobs.waitControlledForeground(pipeline, mem);
            if (!pipeline.done()) {
                mem.pipelineStatus = pipeline.statuses.dup;
                return result;
            }
        }
        foreach (index, child; children) {
            statuses[index] = pipeline is null
                ? mem.jobs.waitForeground(child, mem, mem.foregroundPipelineGroup)
                : pipeline.statuses[index];
            if (statuses[index] == 141 && mem.options.get("sigpipe_status_ok")) statuses[index] = 0;
        }
        mem.pipelineStatus = statuses.dup;
        if (mem.pipefail) {
            foreach_reverse (status; statuses) if (status != 0) return status;
        }
        return statuses[$ - 1];
    } else {
        throw new YshError("source pipelines require POSIX process support");
    }
}

struct SourceCapture {
    string stdoutText;
    string stderrText;
    int status;
}

/// core/executor.py:CaptureStdout/Capture3 share process isolation and the
/// inherit_errexit rule. Poll both output descriptors while the child runs:
/// draining one stream to EOF first can deadlock on a full second pipe.
SourceCapture captureSource(string source, Memory mem,
        int delegate(string, Memory) executeStage, bool captureErrors = false) {
    mem.requireImpure("Captured commands");
    version (Posix) {
        auto links = new Pipe[captureErrors ? 2 : 1];
        foreach (ref link; links) link = pipe();
        mem.outputFile.flush();
        mem.errorFile.flush();
        auto child = fork();
        if (child < 0) {
            foreach (ref link; links) link.close();
            throw new YshError("fork failed for command substitution");
        }
        if (child == 0) {
            signal(SIGPIPE, SIG_DFL);
            prepareSubProgram(mem);
            foreach (ref link; links) link.readEnd.close();
            mem.outputFile = links[0].writeEnd;
            if (captureErrors) mem.errorFile = links[1].writeEnd;
            mem.returnMode = ReturnMode.shell;
            if (!mem.options.get("inherit_errexit")) mem.errexit = false;
            int status;
            try {
                status = executeStage(source, mem);
            } catch (ShellExit control) {
                status = control.status;
            } catch (ProcReturn control) {
                status = control.status;
            } catch (LoopControl control) {
                control.reportProcessBoundary(mem);
                status = 1;
            } catch (InterpreterFailure error) {
                mem.errorFile.writeln("ysh-d: internal interpreter failure: ", error.msg);
                status = 1;
            } catch (YshError error) {
                mem.errorFile.writeln("ysh-d: ", error.msg);
                status = error.status;
            } catch (ErrnoException error) {
                mem.diagnostic("ysh-d: I/O error (main): " ~ error.msg);
                status = 2;
            } catch (Throwable error) {
                mem.errorFile.writeln("ysh-d: ", error.msg);
                mem.errorFile.flush();
                status = 3;
            }
            mem.outputFile.flush();
            mem.errorFile.flush();
            mem.trace.writeProcessMetrics(mem);
            if (mem.crashDump !is null) mem.crashDump.write(mem, status);
            _exit(status);
        }
        auto tracked = mem.jobs.registerForeground(child);
        foreach (ref link; links) link.writeEnd.close();
        scope (exit) {
            foreach (ref link; links) link.close();
            if (!tracked.done) mem.jobs.waitForeground(tracked);
        }
        mem.trace.processStart(child, TraceProcessKind.commandSub, [], mem);
        pollfd[] descriptors;
        foreach (ref link; links) descriptors ~= pollfd(link.readEnd.fileno(), POLLIN, 0);
        auto remaining = descriptors.length;
        SourceCapture result;
        char[4096] buffer;
        while (remaining) {
            int ready;
            do {
                ready = poll(descriptors.ptr, descriptors.length, -1);
                if (ready < 0 && errno == EINTR) mem.traps.runPending(mem);
            } while (ready < 0 && errno == EINTR);
            if (ready < 0) throw new YshError("Oils I/O error (poll): " ~ to!string(strerror(errno)), 2);
            foreach (index, ref descriptor; descriptors) {
                if (descriptor.fd < 0 || descriptor.revents == 0) continue;
                auto count = read(descriptor.fd, buffer.ptr, buffer.length);
                if (count < 0) {
                    if (errno == EINTR) continue;
                    throw new YshError("Oils I/O error (read): " ~ to!string(strerror(errno)), 2);
                }
                if (count == 0) {
                    descriptor.fd = -1;
                    links[index].readEnd.close();
                    --remaining;
                } else if (index == 0) result.stdoutText ~= buffer[0 .. cast(size_t)count];
                else result.stderrText ~= buffer[0 .. cast(size_t)count];
            }
        }
        result.status = mem.jobs.waitForeground(tracked, mem);
        return result;
    } else {
        throw new YshError("command substitution requires POSIX process support");
    }
}

/// Shell command substitution drops NUL bytes; Capture3 retains all bytes.
/// Its terminal status belongs to the parent shell's command-substitution
/// register, unlike the expression-level capture methods.
string captureSourceOutput(string source, Memory mem,
        int delegate(string, Memory) executeStage) {
    auto result = captureSource(source, mem, executeStage);
    // With command_sub_errexit, RunCommandSub reports failure directly and
    // leaves the caller's status register alone. The POSIX path records the
    // substitution status for assignment-only commands instead.
    if (!mem.options.get("command_sub_errexit")) mem.lastStatus = result.status;
    ++mem.commandSubEpoch;
    mem.commandSubLastStatus = result.status;
    return result.stdoutText.replace("\0", "");
}

private int launchExternal(string[] argv, File input, File output,
        File errors, YshDict childEnvironment, bool replaceProcess = false,
        bool useDefaultPath = false, int[int] extraDescriptors = null,
        bool hasArgumentZero = false, string argumentZero = "", bool explicitExec = false,
        string resolvedPath = "", JobTerminal terminal = null, ForegroundLaunch* gate = null,
        bool standalone = false) {
    if (argv.length == 0 || argv[0].length == 0) {
        throw new YshError("external command needs a program name");
    }

    version (Posix) {
        // Shell lookup has already selected one pathname in the parent.
        // Child environment export rules are independent of PATH lookup.
        const(char)*[] arguments;
        foreach (index, word; argv)
            arguments ~= toStringz(index == 0 && hasArgumentZero ? argumentZero : word);
        arguments ~= null;
        const(char)*[] environment;
        environment.reserve(childEnvironment.length + 1);
        foreach (name, value; childEnvironment)
            environment ~= toStringz(name ~ "=" ~ value.stringValue);
        environment ~= null;
        string[] paths = [resolvedPath];
        if (output.isOpen) output.flush();
        if (errors.isOpen) errors.flush();
        if (!replaceProcess) {
            auto child = fork();
            if (child < 0) throw new YshError("fork failed for external command");
            if (child != 0) return child;
            if (terminal !is null) terminal.prepareChild(standalone);
            if (gate !is null) {
                sigaction_t current;
                if (sigaction(SIGINT, null, &current) < 0) _exit(126);
                if (current.sa_handler != SIG_IGN) signal(SIGINT, SIG_DFL);
                awaitForegroundLaunch(*gate);
            }
        }
        // Explicit exec inherits ignored signal dispositions. The kernel
        // resets caught handlers when execve succeeds; no shell trap runs.
        if (!explicitExec) signal(SIGPIPE, SIG_DFL);
        // Snapshot every source above all destination numbers before dup2.
        // Shell fd 3 can otherwise overwrite a File backing stdout or another
        // redirection. Only explicit shell descriptors survive exec.
        int[] targets = [0, 1, 2];
        int[] sources = [input.isOpen ? input.fileno() : -1,
            output.isOpen ? output.fileno() : -1, errors.isOpen ? errors.fileno() : -1];
        int highest = 2;
        foreach (target, source; extraDescriptors) {
            if (source < 0) continue;
            if (target > highest) highest = target;
            targets ~= target;
            sources ~= source;
        }
        if (highest == int.max) _exit(126);
        int[] copies;
        foreach (index, source; sources) {
            if (source < 0) { copies ~= -1; continue; }
            auto copy = fcntl(source, F_DUPFD, highest + 1);
            if (copy < 0) _exit(126);
            copies ~= copy;
        }
        foreach (index, copy; copies) {
            if (copy < 0) close(targets[index]);
            else if (dup2(copy, targets[index]) < 0) _exit(126);
        }
        for (int descriptor = 3; descriptor <= highest; ++descriptor) {
            auto binding = descriptor in extraDescriptors;
            if (binding is null || *binding < 0) close(descriptor);
        }
        closeDescriptorsFrom(highest + 1);
        if (resolvedPath is null) {
            auto message = format("ysh-d: Command '%s' not found (OILS-ERR-100)\n", argv[0]);
            write(2, message.ptr, message.length);
            _exit(127);
        }
        int lastError = ENOENT;
        bool denied;
        foreach (path; paths) {
            execve(toStringz(path), arguments.ptr, environment.ptr);
            lastError = errno;
            if (lastError == ENOEXEC) {
                // Reference ExternalProgram._Exec retries executable files
                // without a shebang through /bin/sh. This is the external-file
                // OS boundary; YSH program text is always parsed by D.
                const(char)*[] retry = [toStringz("/bin/sh"), toStringz(path)];
                retry ~= arguments[1 .. $];
                execve(toStringz("/bin/sh"), retry.ptr, environment.ptr);
                lastError = errno;
                break;
            }
            if (lastError == EACCES) { denied = true; continue; }
            if (lastError != ENOENT && lastError != ENOTDIR) break;
        }
        if (denied && (lastError == ENOENT || lastError == ENOTDIR)) lastError = EACCES;
        auto message = format("ysh-d: %s: %s\n", argv[0], to!string(strerror(lastError)));
        write(2, message.ptr, message.length);
        _exit(lastError == EACCES ? 126 : 127);
        assert(0);
    } else {
        throw new YshError("external commands require POSIX process support");
    }
}

/// Execute an already-parsed argv vector at the operating-system boundary.
///
/// This deliberately receives words rather than source text: YSH parsing and
/// expansion stay in the D implementation, while process creation itself is a
/// normal POSIX/library boundary.
int runExternal(string[] argv, Memory mem, bool useDefaultPath = false) {
    import yshd.command_lookup : lookupExecutable, defaultCommandPath;
    if (!argv.length) throw new YshError("external command needs a program name");
    if (mem.pureEvaluation) return mem.rejectPureCommand(argv[0]);
    auto environment = mem.childEnvironment();
    auto path = useDefaultPath ? lookupExecutable(argv[0], defaultCommandPath.split(":")) :
        mem.searchPath.cachedLookup(argv[0]);
    if (path is null) {
        mem.writeDiagnostic("ysh-d: Command '" ~ argv[0] ~ "' not found (OILS-ERR-100)");
        return 127;
    }
    auto replacing = mem.canReplaceProcess && !mem.traps.hasActions() && !mem.jobs.hasHereInputWriters() &&
        (mem.processSubstitutions is null || !mem.processSubstitutions.needsWaiter(mem.jobs));
    if (replacing) mem.trace.exec(argv, mem);
    auto terminal = mem.jobs.terminal;
    auto controlled = terminal !is null && !replacing;
    auto joinsPipeline = controlled && mem.foregroundPipelineGroup != 0;
    auto standalone = controlled && !joinsPipeline;
    auto pipeline = joinsPipeline ? mem.jobs.pendingPipeline : null;
    ForegroundLaunch gate;
    if (controlled) gate = ForegroundLaunch.open();
    scope (exit) if (controlled) gate.close();
    auto child = launchExternal(argv, mem.descriptorFile(0), mem.descriptorFile(1),
        mem.descriptorFile(2), environment, replacing, useDefaultPath, descriptorsForExec(mem),
        false, "", false, path, terminal, controlled ? &gate : null, standalone || pipeline !is null);
    if (standalone) {
        auto job = mem.jobs.add([child], child, false, ["Simple"]);
        return startControlledForeground(job, mem, gate, TraceProcessKind.external, argv);
    }
    auto tracked = mem.jobs.registerForeground(child);
    bool released;
    bool transferred;
    scope (exit) if (!transferred && !tracked.done) {
        if (joinsPipeline && !released) kill(child, SIGKILL);
        mem.jobs.waitForeground(tracked);
    }
    if (joinsPipeline) {
        startForegroundPipelineMembers(gate, [tracked], mem, TraceProcessKind.external, argv);
        released = true;
        if (pipeline !is null) {
            mem.jobs.pendingPipeline = null;
            pipeline.group = mem.foregroundPipelineGroup;
            mem.jobs.appendPipelineChildren(pipeline, [tracked]);
            transferred = true;
            return mem.jobs.waitFor(pipeline, mem, false, true);
        }
    } else mem.trace.processStart(child, TraceProcessKind.external, argv, mem);
    return mem.jobs.waitForeground(tracked, mem, mem.foregroundPipelineGroup);
}

/// builtin/process_osh.py:Exec bypasses command/proc/builtin lookup and replaces
/// this process. Keep the executable path distinct from an overridden argv[0].
void execExternal(string[] argv, Memory mem, bool hasArgumentZero = false, string argumentZero = "") {
    if (!argv.length) throw new YshError("exec requires a program");
    mem.requireImpure("Process replacements");
    auto environment = mem.childEnvironment();
    auto path = mem.searchPath.cachedLookup(argv[0]);
    if (path is null)
        throw new YshError("exec: '" ~ argv[0] ~ "' not found", 127);
    auto tracedArguments = argv.dup;
    if (hasArgumentZero) tracedArguments[0] = argumentZero;
    mem.trace.exec(tracedArguments, mem);
    if (mem.foregroundPipelineGroup) mem.jobs.terminal.reclaim();
    launchExternal(argv, mem.descriptorFile(0), mem.descriptorFile(1), mem.descriptorFile(2),
        environment, true, false, descriptorsForExec(mem),
        hasArgumentZero, argumentZero, true, path);
    assert(0);
}

/// Execute a pipeline of already-expanded argv vectors.
///
/// Pipes are created by the D runtime and connected directly between child
/// processes. No POSIX shell is invoked to reinterpret YSH source.
int runPipeline(string[][] commands, Memory mem) {
    if (commands.length == 0) {
        throw new YshError("pipeline needs at least one command");
    }
    if (commands.length == 1) {
        return runExternal(commands[0], mem);
    }
    mem.requireImpure("Pipelines");

    Pipe[] links;
    links.reserve(commands.length - 1);
    foreach (_; 0 .. commands.length - 1) {
        links ~= pipe();
    }

    ForegroundChild[] children;
    children.reserve(commands.length);
    scope (exit) {
        foreach (ref link; links) link.close();
        foreach (child; children) if (!child.done) mem.jobs.waitForeground(child);
    }
    foreach (index, command; commands) {
        auto input = index == 0 ? mem.inputFile : links[index - 1].readEnd;
        auto output = index + 1 == commands.length ? mem.outputFile : links[index].writeEnd;
        auto environment = mem.childEnvironment();
        auto path = index + 1 == commands.length ? mem.searchPath.cachedLookup(command[0]) :
            mem.searchPath.lookupForSubprogram(command[0]);
        auto child = launchExternal(command, input, output, mem.errorFile,
            environment, false, false, descriptorsForExec(mem), false, "", false, path, mem.jobs.terminal);
        if (command.length) mem.trace.recordExternal(command[0]);
        children ~= mem.jobs.registerForeground(child);
    }

    // Only the children should retain the pipe descriptors. Closing the
    // parent's copies is required for readers to observe EOF.
    foreach (ref link; links) {
        link.close();
    }

    int status;
    int[] statuses;
    foreach (index, child; children) {
        auto childStatus = mem.jobs.waitForeground(child, mem);
        if (childStatus == 141 && mem.options.get("sigpipe_status_ok")) childStatus = 0;
        statuses ~= childStatus;
        if ((mem.pipefail && childStatus != 0) ||
                (!mem.pipefail && index + 1 == children.length)) {
            status = childStatus;
        }
    }
    mem.pipelineStatus = statuses;
    return status;
}

unittest {
    // Keep unit tests independent of PATH and process availability. Process
    // execution is exercised by the CLI workflow on the actual runner.
}

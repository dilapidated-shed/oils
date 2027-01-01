module yshd.jobs;

import std.conv : to, ConvException;
import core.stdc.errno : errno, EINTR, ECHILD;
import core.stdc.string : strerror;
import core.sys.posix.sys.wait;
import core.sys.posix.sys.stat : fstat, stat_t;
import core.sys.posix.signal : kill, SIGCONT, SIGINT;
import core.sys.posix.unistd : getpgrp, tcsetpgrp, isatty;

import yshd.job_terminal : JobTerminal;
import yshd.state : Memory;
import yshd.traps : TrapState;
import yshd.value : YshError, UsageError;
import yshd.program : ShellExit;

enum ChildState { running, stopped, done }

/// Status belongs to the launch that registered the PID, even after the
/// child has been reaped on behalf of another foreground or background wait.
class ForegroundChild {
    immutable int pid;
    private immutable bool hereInput;
    package bool done;
    package int status;

    this(int pid, bool hereInput) {
        this.pid = pid;
        this.hereInput = hereInput;
    }
}

package struct HereInputWriter {
    ForegroundChild child;
    stat_t pipeIdentity;
    long previousBackgroundPid;

    private bool samePipe(int descriptor) const {
        stat_t current;
        return descriptor >= 0 && fstat(descriptor, &current) == 0 &&
            current.st_dev == pipeIdentity.st_dev && current.st_ino == pipeIdentity.st_ino;
    }

    /// A retained binding or a child may still read from this writer.
    bool hasPotentialReader(Memory mem) const {
        if (previousBackgroundPid != mem.lastBackgroundPid ||
                (mem.jobs.controlEnabled && mem.jobs.hasStoppedJob())) return true;
        foreach (descriptor; 0 .. 3)
            if (samePipe(mem.physicalDescriptor(descriptor))) return true;
        foreach (descriptor; mem.extraDescriptors)
            if (samePipe(descriptor)) return true;
        return false;
    }
}

/// One background process or pipeline. PidForWait is the last pipeline PID;
/// the process group leader is separate, as in core/process.py.
class Job {
    int id;
    int[] pids;
    int[] statuses;
    ChildState[] states;
    string[] descriptions;
    int group;
    bool visible;
    bool consumed;
    private bool foreground;

    this(int[] pids, int group, bool visible, string[] descriptions) {
        this.pids = pids;
        this.group = group;
        this.visible = visible;
        this.descriptions = descriptions;
        statuses.length = pids.length;
        states.length = pids.length;
    }

    int pidForWait() { return pids[$ - 1]; }
    bool done() { foreach (state; states) if (state != ChildState.done) return false; return true; }
    bool running() { foreach (state; states) if (state == ChildState.running) return true; return false; }
    int status() {
        if (!done()) foreach (i, state; states) if (state == ChildState.stopped) return statuses[i];
        return statuses[$ - 1];
    }
}

class JobTable {
    bool controlEnabled;
    JobTerminal terminal;
    package Job pendingPipeline;
    // The CLI owns all of its child launches. Embedded callers may have
    // unrelated children and keep foreground waits restricted to their PID.
    bool ownsAllChildren;
    private Job[] jobs;
    private Job[] inheritedJobs;
    private ForegroundChild[int] foregroundChildren;
    private size_t hereInputChildren;
    private HereInputWriter[] deferredHereInputs;
    private bool reapingHereInputs;
    private int nextId = 1;

    /// A forked shell can list the parent's jobs but cannot wait for them
    /// or resolve their job IDs for signals and foreground control.
    package JobTable forSubprogram() {
        auto child = new JobTable();
        child.ownsAllChildren = ownsAllChildren;
        child.inheritedJobs = inheritedJobs;
        foreach (job; jobs) if (job.visible && !job.consumed) child.inheritedJobs ~= job;
        if (child.inheritedJobs.length) child.nextId = child.inheritedJobs[$ - 1].id + 1;
        return child;
    }

    Job add(int[] pids, int group, bool visible, string[] descriptions) {
        auto job = new Job(pids, group, visible, descriptions);
        if (visible) job.id = nextId++;
        jobs ~= job;
        return job;
    }

    /// Release a job record after its owner has collected its children.
    void discard(Job job) {
        foreach (index, current; jobs) {
            if (current is job) {
                jobs = jobs[0 .. index] ~ jobs[index + 1 .. $];
                return;
            }
        }
    }

    private Job record(int pid, int rawStatus) {
        foreach (job; jobs) foreach (i, child; job.pids) if (child == pid && job.states[i] != ChildState.done) {
            if (WIFEXITED(rawStatus)) { job.states[i] = ChildState.done; job.statuses[i] = WEXITSTATUS(rawStatus); }
            else if (WIFSIGNALED(rawStatus)) { job.states[i] = ChildState.done; job.statuses[i] = 128 + WTERMSIG(rawStatus); }
            else if (WIFSTOPPED(rawStatus)) { job.states[i] = ChildState.stopped; job.statuses[i] = 128 + WSTOPSIG(rawStatus); }
            return job;
        }
        return null;
    }

    private void consume(Job job) {
        if (job.done()) job.consumed = true;
    }

    ForegroundChild registerForeground(int pid, bool hereInput = false) {
        auto child = new ForegroundChild(pid, hereInput);
        assert(pid !in foregroundChildren);
        foregroundChildren[pid] = child;
        if (hereInput) ++hereInputChildren;
        return child;
    }

    // The launch gate assigns a common process group before the final
    // command runs. Transfer the live PID registrations to one job. Only
    // that job should receive stop reports or survive a return to the prompt.
    package void appendPipelineChildren(Job job, ForegroundChild[] children) {
        foreach (child; children) {
            assert(!child.hereInput);
            if (!child.done) foregroundChildren.remove(child.pid);
            job.pids ~= child.pid;
            job.states ~= child.done ? ChildState.done : ChildState.running;
            job.statuses ~= child.status;
            job.descriptions ~= "Simple";
        }
    }

    bool hasHereInputWriters() const { return hereInputChildren != 0; }

    bool hasStoppedJob() {
        foreach (job; jobs) foreach (state; job.states) if (state == ChildState.stopped) return true;
        return false;
    }

    package void deferHereInput(HereInputWriter writer) {
        if (!writer.child.done) deferredHereInputs ~= writer;
    }

    void reapDeferredHereInputs(Memory mem) {
        if (reapingHereInputs || !deferredHereInputs.length) return;
        reapingHereInputs = true;
        scope (exit) reapingHereInputs = false;
        size_t index;
        while (index < deferredHereInputs.length) {
            const writer = deferredHereInputs[index];
            auto child = deferredHereInputs[index].child;
            if (!child.done) {
                if (writer.hasPotentialReader(mem)) {
                    WaitEvent event;
                    waitOne(child.pid, event, mem, false, true);
                } else waitForeground(child, mem);
            }
            if (child.done) {
                deferredHereInputs[index] = deferredHereInputs[$ - 1];
                deferredHereInputs.length = deferredHereInputs.length - 1;
            } else ++index;
        }
    }

    private struct WaitEvent {
        Job job;
        bool observed;
        int exitedPid;
        int exitStatus;
    }

    private int waitOne(int pid, out WaitEvent event, Memory mem, bool wantStops = true,
            bool noHang = false) {
        while (true) {
            int raw;
            auto result = waitpid(pid, &raw, (wantStops ? WUNTRACED : 0) | (noHang ? WNOHANG : 0));
            if (result == 0) return 0;
            if (result > 0) {
                event.observed = true;
                import yshd.process : reportChildSignal;
                if (WIFEXITED(raw) || WIFSIGNALED(raw)) {
                    event.exitedPid = result;
                    event.exitStatus = WIFEXITED(raw) ? WEXITSTATUS(raw) : 128 + WTERMSIG(raw);
                    if (auto child = result in foregroundChildren) {
                        (*child).done = true;
                        (*child).status = event.exitStatus;
                        if ((*child).hereInput) --hereInputChildren;
                        foregroundChildren.remove(result);
                        if (mem !is null) mem.trace.processEnd(result, event.exitStatus, mem);
                        reportChildSignal(raw, mem);
                        return 0;
                    }
                }
                event.job = record(result, raw);
                if (ownsAllChildren && event.job is null && !(result in foregroundChildren))
                    throw new YshError("reaped an unregistered shell child " ~ to!string(result), 127);
                if (mem !is null) {
                    reportChildSignal(raw, mem);
                    auto job = event.job;
                    // A background reader can stop on SIGTTIN while another
                    // job owns the terminal. Report it without reclaiming the
                    // terminal, including when the last member just exited.
                    if (job !is null && job.visible && !job.foreground &&
                            !job.running() && !job.done() && mem.options.get("interactive"))
                        reportStopped(job, mem);
                    if (event.exitedPid) {
                        if (job !is null && job.visible && !job.foreground && job.done() &&
                                mem.options.get("interactive")) {
                            auto kind = job.pids.length > 1 ? "PGID" : "PID";
                            mem.errorFile.writef("[%%%d] %s %d Done\n", job.id, kind, job.pids[0]);
                        }
                        mem.trace.processEnd(result, event.exitStatus, mem);
                    }
                }
                return 0;
            }
            if (errno == ECHILD) return -1;
            if (errno == EINTR) {
                auto number = TrapState.interruptSignal();
                if (number) return 128 + number;
                continue;
            }
            throw new YshError("waitpid failed: " ~ to!string(strerror(errno)), 2);
        }
    }

    /// Report child transitions before the next interactive prompt. Leave the
    /// reaped job in the table so an explicit wait can still read its status.
    void pollInteractive(Memory mem) {
        if (!ownsAllChildren) return;
        while (true) {
            WaitEvent event;
            if (waitOne(-1, event, mem, true, true) != 0 || !event.observed) return;
        }
    }

    int waitForeground(ForegroundChild child, Memory mem = null, int interruptGroup = 0) {
        auto pid = mem !is null && ownsAllChildren ? -1 : child.pid;
        while (!child.done) {
            WaitEvent event;
            auto result = waitOne(pid, event, mem, false);
            if (result < 0)
                throw new YshError("child status is unavailable for PID " ~ to!string(child.pid), 127);
            if (result > 0 && mem !is null) {
                try {
                    mem.traps.runPending(mem);
                } catch (ShellExit control) {
                    if (control.status == 130) {
                        if (interruptGroup) kill(-interruptGroup, SIGINT);
                        else if (!child.done) kill(child.pid, SIGINT);
                    }
                    waitForeground(child);
                    throw control;
                }
            }
        }
        return child.status;
    }

    int waitFor(Job job, Memory mem, bool interruptible = true, bool tailOnly = false) {
        while (tailOnly ? job.states[$ - 1] == ChildState.running : job.running()) {
            int pid;
            if (tailOnly) pid = job.pidForWait();
            else foreach (i, state; job.states) if (state == ChildState.running) { pid = job.pids[i]; break; }
            WaitEvent event;
            auto interrupted = waitOne(ownsAllChildren ? -1 : pid, event, mem);
            if (interrupted > 0) {
                if (interruptible) return interrupted;
                mem.traps.runPending(mem);
            } else if (interrupted == -1) {
                // An untracked reaper must not manufacture a successful status.
                throw new YshError("child status is unavailable for PID " ~ to!string(pid), 127);
            }
        }
        // Only after the final stage releases the shell's pipe reader can
        // we wait for a producer which may be blocked on a full pipe.
        if (tailOnly) return job.statuses[$ - 1];
        auto status = job.status();
        consume(job);
        return status;
    }

    private void settleControlledForeground(Job job, bool interrupted) {
        if (job.done()) return;
        // A signal sent directly to the shell PID does not reach the
        // terminal's foreground group. Forward it before leaving the shell.
        if (interrupted) kill(-job.group, SIGINT);
        foreach (index, pid; job.pids) {
            while (job.states[index] != ChildState.done) {
                if (job.states[index] == ChildState.stopped) {
                    if (!interrupted) break;
                    // Deliver the queued interrupt even if a stop arrived
                    // just before the shell processed its own SIGINT.
                    kill(pid, SIGCONT);
                    job.states[index] = ChildState.running;
                }
                WaitEvent event;
                if (waitOne(pid, event, null) < 0) break;
            }
        }
    }

    /// The launcher (or fg) has already given the terminal to the job.
    int waitControlledForeground(Job job, Memory mem) {
        assert(terminal !is null && job.group > 0);
        scope (exit) {
            terminal.reclaim(mem.foregroundPipelineGroup);
            if (job.done()) discard(job);
        }
        int status;
        try {
            status = waitFor(job, mem, false);
        } catch (ShellExit control) {
            settleControlledForeground(job, control.status == 130);
            throw control;
        }
        if (!job.done()) {
            if (!job.visible) {
                job.visible = true;
                job.id = nextId++;
            }
            reportStopped(job, mem);
        }
        return status;
    }

    private void reportStopped(Job job, Memory mem) {
        foreach (index, state; job.states) if (state == ChildState.stopped) {
            mem.errorFile.writef("\n[%%%d] PID %d Stopped with signal %d\n",
                job.id, job.pids[index], job.statuses[index] - 128);
            return;
        }
    }

    // ProcessGroupId() in core/process.py gives kill a positive leader PID.
    // Without terminal job control the group field is zero. Never forward that
    // sentinel to kill(2), where it would signal the shell's whole group.
    int signalTarget(string spec) {
        auto job = find(spec, true);
        if (job is null || !job.pids.length || job.pids[0] <= 0 ||
                job.states[0] == ChildState.done)
            throw new UsageError("kill: got invalid job ID '" ~ spec ~ "'");
        return job.pids[0];
    }

    private bool selectable(Job job, bool resumableOnly) {
        return job.visible && !job.consumed && (!resumableOnly || !job.done());
    }

    // Use the same selection rules as fg. A pipeline is stopped only when
    // it has stopped members and no member is still running. Never wait for
    // children here or expose inherited IDs that this shell cannot resolve.
    package int[] completionJobIds(bool stoppedOnly) {
        int[] ids;
        foreach (job; jobs)
            if (selectable(job, true) && (!stoppedOnly || !job.running())) ids ~= job.id;
        return ids;
    }

    private Job find(string word, bool resumableOnly = false) {
        if (!word.length || word[0] == '%') {
            if (!word.length || word == "%" || word == "%%" || word == "%+" || word == "%-") {
                // core/process.py:GetCurrentAndPreviousJobs prefers stopped
                // jobs over newer running ones. A lone job owns both specs.
                Job current;
                foreach (running; [false, true]) foreach_reverse (job; jobs) {
                    if (!selectable(job, true) || job.running() != running) continue;
                    if (word != "%-" || current !is null) return job;
                    current = job;
                }
                return current;
            }
            // Only % followed by decimal digits selects by number. A job
            // name must not accidentally resolve to a signed job number.
            foreach (c; word[1 .. $]) if (c < '0' || c > '9') return null;
            int id;
            try { id = to!int(word[1 .. $]); }
            catch (ConvException error) { return null; }
            foreach (job; jobs) if (selectable(job, resumableOnly) && job.id == id) return job;
        } else {
            int pid;
            try { pid = to!int(word); }
            catch (Exception error) { throw new UsageError("expected PID or jobspec, got '" ~ word ~ "'"); }
            foreach_reverse (job; jobs) if (selectable(job, resumableOnly) && job.pidForWait() == pid) return job;
        }
        return null;
    }

    int waitBuiltin(string[] words, Memory mem) {
        bool next, all, verbose;
        size_t index;
        for (; index < words.length; ++index) {
            auto word = words[index];
            if (word == "--") { ++index; break; }
            if (word == "-n") next = true;
            else if (word == "--all") all = true;
            else if (word == "--verbose") verbose = true;
            else if (word.length > 1 && word[0] == '-') throw new UsageError("wait: invalid flag " ~ word);
            else break;
        }
        auto ids = words[index .. $];
        if (ids.length) {
            Job[] selected;
            foreach (word; ids) {
                auto job = find(word);
                if (job is null) {
                    // A jobspec can refer to a job already consumed by
                    // wait. Only a non-job, non-PID operand is a usage error.
                    mem.errorFile.writeln("Job ", word, " wasn't found");
                    return 127;
                }
                selected ~= job;
            }
            int status;
            foreach (job; selected) {
                status = waitFor(job, mem);
                if (!job.done() || (status >= 128 && TrapState.interruptSignal())) break;
            }
            return status;
        }
        bool haveRunning;
        foreach (job; jobs) if (job.visible && !job.consumed && job.running()) haveRunning = true;
        if (!haveRunning) return next ? 127 : 0;
        const checkEachExit = all && !next;
        int result;
        while (true) {
            WaitEvent event;
            auto interrupted = waitOne(-1, event, mem);
            if (interrupted > 0) return interrupted;
            if (interrupted < 0) return next ? 127 : result;
            auto changed = event.job;
            // wait --all remembers failures from every child reaped by this
            // invocation. Other forms of wait still return the job's status.
            if (checkEachExit && changed !is null && changed.visible && event.exitedPid) {
                if (verbose)
                    mem.errorFile.writeln("(wait) PID ", event.exitedPid, " exited with status ", event.exitStatus);
                if (event.exitStatus != 0) {
                    result = 1;
                    if (verbose) mem.errorFile.writeln("wait --all: will fail with status 1");
                }
            }
            if (changed !is null && changed.visible && changed.done()) {
                auto code = changed.status();
                consume(changed);
                if (verbose && !checkEachExit)
                    mem.errorFile.writeln("(wait) PID ", changed.pidForWait(), " exited with status ", code);
                if (next) return code;
            }
            haveRunning = false;
            foreach (job; jobs) if (job.visible && !job.consumed && job.running()) haveRunning = true;
            if (!haveRunning) return result;
        }
    }

    int jobsBuiltin(string[] words, Memory mem) {
        bool pidOnly, showDebug;
        foreach (word; words) {
            if (word == "--" || word == "-l") continue;
            if (word == "-p") pidOnly = true;
            else if (word == "--debug") showDebug = true;
            else throw new UsageError("jobs: unexpected argument " ~ word);
        }
        auto displayJobs = inheritedJobs.length ? inheritedJobs ~ jobs : jobs;
        foreach (job; displayJobs) if (job.visible && !job.consumed) {
            if (pidOnly) { mem.outputFile.writeln(job.pids[0]); continue; }
            foreach (i, pid; job.pids) {
                // core/process.py:Pipeline.DisplayJob currently omits its
                // leader in long/default style. Preserve the reference.
                if (job.pids.length > 1 && i == 0) continue;
                auto id = i == 0 ? "%" ~ to!string(job.id) : "  ";
                auto state = job.states[i] == ChildState.running ? "Running"
                    : job.states[i] == ChildState.done ? "Exited" : "Stopped";
                mem.outputFile.writef("%s %d %7s [subprog] %s\n", id, pid, state, job.descriptions[i]);
            }
        }
        if (showDebug) {
            mem.outputFile.writeln();
            mem.outputFile.writeln("[process debug info]");
            foreach (job; displayJobs) foreach (i, pid; job.pids)
                mem.outputFile.writeln("PID ", pid, " status ", job.statuses[i]);
        }
        return 0;
    }

    /// Resume only groups created by this shell. Unlike fg, leave the
    /// controlling terminal with the shell and retain the job for wait.
    int background(string[] words, Memory mem) {
        if (words.length && words[0] == "--") words = words[1 .. $];
        if (!controlEnabled) {
            mem.errorFile.writeln("bg: job control is disabled");
            return 1;
        }
        if (!words.length) words = [""];
        int status;
        foreach (word; words) {
            auto job = find(word, true);
            // A zero group would address the shell, and -1 would address
            // unrelated processes. Inherited jobs are never selectable.
            if (job is null || job.group <= 1 || job.group == getpgrp()) {
                mem.errorFile.writeln("bg: no such job", word.length ? " " ~ word : "");
                status = 1;
                continue;
            }
            bool stopped;
            foreach (state; job.states) if (state == ChildState.stopped) stopped = true;
            if (!stopped) continue;
            if (kill(-job.group, SIGCONT) < 0) {
                auto failure = errno;
                mem.errorFile.writeln("bg: ", to!string(strerror(failure)));
                status = 1;
                continue;
            }
            foreach (ref state; job.states)
                if (state == ChildState.stopped) state = ChildState.running;
            mem.lastBackgroundPid = job.pidForWait();
            if (mem.options.get("interactive"))
                mem.errorFile.writef("[%%%d] PID %d Continued in background\n", job.id, job.group);
        }
        return status;
    }

    int foreground(string[] words, Memory mem) {
        auto job = find(words.length ? words[0] : "", true);
        if (job is null || !job.group) { mem.errorFile.writeln("fg: No job to put in the foreground"); return 1; }
        job.foreground = true;
        scope (exit) job.foreground = false;
        if (terminal !is null) {
            terminal.giveTo(job.group);
            scope (failure) terminal.reclaim(mem.foregroundPipelineGroup);
            if (kill(-job.group, SIGCONT) < 0) {
                auto failure = errno;
                terminal.reclaim(mem.foregroundPipelineGroup);
                mem.errorFile.writeln("fg: ", to!string(strerror(failure)));
                return 1;
            }
            mem.errorFile.writef("[%%%d] PID %d Continued\n", job.id, job.group);
            foreach (ref state; job.states) if (state == ChildState.stopped) state = ChildState.running;
            return waitControlledForeground(job, mem);
        }
        auto tty = mem.inputFile.fileno();
        auto hasTerminal = isatty(tty) != 0;
        if (hasTerminal && tcsetpgrp(tty, job.group) < 0)
            throw new YshError("cannot give terminal to job: " ~ to!string(strerror(errno)), 2);
        scope (exit) { if (hasTerminal) tcsetpgrp(tty, getpgrp()); }
        if (kill(-job.group, SIGCONT) < 0) { mem.errorFile.writeln("fg: ", to!string(strerror(errno))); return 1; }
        foreach (ref state; job.states) if (state == ChildState.stopped) state = ChildState.running;
        return waitFor(job, mem, false);
    }
}

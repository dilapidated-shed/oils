module yshd.native_io;

import core.stdc.errno;
import core.stdc.string : strerror;
import core.sys.posix.fcntl;
import core.sys.posix.sys.mman;
import core.sys.posix.sys.types : mode_t, off_t;
import core.sys.posix.unistd : close, linkat, symlinkat, unlinkat;
import std.bigint : BigInt;
import std.string : fromStringz, toStringz;
import yshd.value : Value, ValueKind, YshDict, YshObject, YshTypeError;

version (linux) {
    import core.sys.linux.fcntl : fallocate, FALLOC_FL_KEEP_SIZE;
}

private YshObject nativeObject(string kind = "") {
    auto obj = new YshObject(null, new YshDict());
    if (kind.length) obj.properties.set("native kind", Value.str(kind));
    return obj;
}

private string errnoName(int number) {
    switch (number) {
    case EACCES: return "EACCES";
    case EBADF: return "EBADF";
    case EEXIST: return "EEXIST";
    case EINVAL: return "EINVAL";
    case EIO: return "EIO";
    case EISDIR: return "EISDIR";
    case ELOOP: return "ELOOP";
    case ENAMETOOLONG: return "ENAMETOOLONG";
    case ENOENT: return "ENOENT";
    case ENOMEM: return "ENOMEM";
    case ENOSPC: return "ENOSPC";
    case ENOTDIR: return "ENOTDIR";
    case ENOTSUP: return "ENOTSUP";
    case EPERM: return "EPERM";
    case EOVERFLOW: return "EOVERFLOW";
    case EROFS: return "EROFS";
    default: return "ERRNO";
    }
}

private Value result(int number = 0, Value value = Value.init) {
    auto answer = nativeObject();
    answer.properties.set("ok", Value.boolean(number == 0));
    answer.properties.set("value", value);
    if (number == 0) answer.properties.set("error", Value.nullValue());
    else {
        auto error = nativeObject("NativeError");
        error.properties.set("number", Value.integer(number));
        error.properties.set("name", Value.str(errnoName(number)));
        auto message = strerror(number);
        error.properties.set("message", Value.str(message is null ? "unknown native error" : message.fromStringz.idup));
        answer.properties.set("error", Value.object(error));
    }
    return Value.object(answer);
}

private YshObject descriptorObject(int token, bool directory, bool borrowed = false) {
    auto descriptor = nativeObject("FileDescriptor");
    descriptor.properties.set("token", Value.integer(token));
    descriptor.properties.set("directory", Value.boolean(directory));
    descriptor.properties.set("borrowed", Value.boolean(borrowed));
    descriptor.properties.set("closed", Value.boolean(false));
    return descriptor;
}

private Value mappingObject(int token, BigInt length) {
    auto address = nativeObject("Address");
    address.properties.set("token", Value.integer(token));
    address.properties.set("valid", Value.boolean(true));
    auto mapping = nativeObject("Mapping");
    mapping.properties.set("address", Value.object(address));
    mapping.properties.set("length", Value.integer(length));
    mapping.properties.set("active", Value.boolean(true));
    return Value.object(mapping);
}

private Value requireProperty(YshObject object, string name, ValueKind kind) {
    auto property = object.properties.find(name);
    if (property is null || property.kind != kind)
        throw new YshTypeError("Expected native " ~ name ~ " property");
    return *property;
}

private void requireKind(YshObject object, string kind) {
    if (requireProperty(object, "native kind", ValueKind.stringValue).stringValue != kind)
        throw new YshTypeError("Expected native " ~ kind);
}

private int tokenOf(YshObject object, string kind) {
    requireKind(object, kind);
    const token = requireProperty(object, "token", ValueKind.integer).integerValue;
    if (token < BigInt(0) || token > BigInt(int.max))
        throw new YshTypeError("Native handle token is out of range");
    return cast(int)token;
}

private int descriptorToken(YshObject object) {
    if (requireProperty(object, "closed", ValueKind.boolean).booleanValue)
        throw new YshTypeError("FileDescriptor is closed");
    return tokenOf(object, "FileDescriptor");
}

private YshObject mappingAddress(YshObject object) {
    requireKind(object, "Mapping");
    if (!requireProperty(object, "active", ValueKind.boolean).booleanValue)
        throw new YshTypeError("Mapping is not active");
    auto address = requireProperty(object, "address", ValueKind.objectValue).objectValue;
    if (!requireProperty(address, "valid", ValueKind.boolean).booleanValue)
        throw new YshTypeError("Mapping address is not valid");
    return address;
}

private int rangeChecked(T)(BigInt number, out T output) {
    if (number < BigInt(0)) return EINVAL;
    if (number > BigInt(ulong.max)) return ERANGE;
    if (number > BigInt(T.max)) return EOVERFLOW;
    output = cast(T)number;
    return 0;
}

private struct Arguments {
    Value[] positional;
    YshDict named;
    size_t used;

    Value require(ValueKind kind, string description) {
        if (used == positional.length || positional[used].kind != kind)
            throw new YshTypeError("Expected " ~ description);
        return positional[used++];
    }

    Value optional(Value fallback) {
        if (used == positional.length) return fallback;
        return positional[used++];
    }

    Value keyword(string name, Value fallback) {
        if (named is null) return fallback;
        auto value = named.find(name);
        if (value is null) return fallback;
        if (value.kind != fallback.kind) throw new YshTypeError("Invalid type for " ~ name);
        auto answer = *value;
        named.erase(name);
        return answer;
    }

    string[] keywordFlags(string name, string[] fallback) {
        if (named is null || !named.contains(name)) return fallback;
        return flagNames(keyword(name, Value.list([])));
    }

    void done() {
        if (positional.length != used) throw new YshTypeError("Unexpected native positional arguments");
        if (named !is null && named.length) throw new YshTypeError("Unexpected native named arguments");
    }
}

private string[] flagNames(Value flags) {
    string[] names;
    foreach (flag; flags.listValue.items) {
        if (flag.kind != ValueKind.stringValue) throw new YshTypeError("Native flags must be text names");
        names ~= flag.stringValue;
    }
    return names;
}

private int openFlags(string[] flags) {
    int mask, access;
    foreach (flag; flags) {
        switch (flag) {
        case "read-only": mask |= O_RDONLY; ++access; break;
        case "write-only": mask |= O_WRONLY; ++access; break;
        case "read-write": mask |= O_RDWR; ++access; break;
        case "create": mask |= O_CREAT; break;
        case "exclusive": mask |= O_EXCL; break;
        case "truncate": mask |= O_TRUNC; break;
        case "append": mask |= O_APPEND; break;
        case "directory": mask |= O_DIRECTORY; break;
        case "no-follow": mask |= O_NOFOLLOW; break;
        case "close-on-exec": mask |= O_CLOEXEC; break;
        default: throw new YshTypeError("Unknown openat flag " ~ flag);
        }
    }
    if (access != 1) throw new YshTypeError("openat flags require exactly one access mode");
    return mask;
}

private int protectionFlags(string[] flags) {
    int mask = PROT_NONE;
    foreach (flag; flags) {
        switch (flag) {
        case "none":
            if (flags.length != 1)
                throw new YshTypeError("'none' cannot be combined with other protection names");
            break;
        case "read": mask |= PROT_READ; break;
        case "write": mask |= PROT_WRITE; break;
        case "execute": mask |= PROT_EXEC; break;
        default: throw new YshTypeError("Unknown memory protection name " ~ flag);
        }
    }
    return mask;
}

private int mappingFlags(string[] flags) {
    int mask, sharing;
    foreach (flag; flags) {
        switch (flag) {
        case "private": mask |= MAP_PRIVATE; ++sharing; break;
        case "shared": mask |= MAP_SHARED; ++sharing; break;
        case "anonymous": mask |= MAP_ANON; break;
        default: throw new YshTypeError("Unknown mapping flag " ~ flag);
        }
    }
    if (sharing != 1) throw new YshTypeError("Mapping flags require exactly one of 'private' or 'shared'");
    return mask;
}

private int syncFlags(string[] flags) {
    int mask, kind;
    foreach (flag; flags) {
        switch (flag) {
        case "sync": mask |= MS_SYNC; ++kind; break;
        case "async": mask |= MS_ASYNC; ++kind; break;
        case "invalidate": mask |= MS_INVALIDATE; break;
        default: throw new YshTypeError("Unknown synchronization flag " ~ flag);
        }
    }
    if (kind != 1) throw new YshTypeError("Synchronization flags require exactly one of 'sync' or 'async'");
    return mask;
}

private struct Mapping {
    char* address;
    size_t length;
    int protection;
    bool active;
}

private class Resources {
    int[] files;
    Mapping[] mappings;

    // Handles are process-local indices, independent of the actual file
    // descriptor number or mapped address. A forked shell inherits both.
    int file(int token, bool directory = false) {
        if (token == 0 && directory) return AT_FDCWD;
        return token > 0 && token <= files.length ? files[token - 1] : -1;
    }

    int keepFile(int fd) {
        foreach (index, entry; files) {
            if (entry == -1) {
                files[index] = fd;
                return cast(int)(index + 1);
            }
        }
        if (files.length >= int.max - 1) return 0;
        files ~= fd;
        return cast(int)files.length;
    }

    Mapping* mapping(int token) {
        if (token <= 0 || token > mappings.length || !mappings[token - 1].active) return null;
        return &mappings[token - 1];
    }

    int keepMapping(Mapping mapping) {
        foreach (index, ref entry; mappings) {
            if (!entry.active) {
                entry = mapping;
                return cast(int)(index + 1);
            }
        }
        if (mappings.length >= int.max - 1) return 0;
        mappings ~= mapping;
        return cast(int)mappings.length;
    }
}

enum NativeOperation {
    mmap, munmap, mprotect, msync, readMapping, writeMapping,
    openat, fallocate, close, linkat, symlinkat, unlinkat,
}

class NativeMethod {
    private NativeOperation operation;
    private Resources resources;

    private this(NativeOperation operation, Resources resources) {
        this.operation = operation;
        this.resources = resources;
    }

    Value invoke(Value[] positional, YshDict named) {
        auto args = Arguments(positional, named is null ? null : named.shallowCopy());
        args.require(ValueKind.objectValue, "native namespace");
        final switch (operation) {
        case NativeOperation.openat:
            auto directory = args.require(ValueKind.objectValue, "FileDescriptor").objectValue;
            auto path = args.require(ValueKind.stringValue, "Str path").stringValue;
            auto flags = args.keywordFlags("flags", ["read-only"]);
            auto mode = args.keyword("mode", Value.integer(438)).integerValue;
            args.done();
            auto mask = openFlags(flags);
            if (mode < BigInt(0) || mode > BigInt(4095))
                throw new YshTypeError("openat mode must be between 0 and 4095");
            auto dirfd = resources.file(descriptorToken(directory), true);
            if (dirfd == -1) return result(EBADF);
            auto fd = openat(dirfd, path.toStringz, mask, cast(mode_t)mode);
            if (fd == -1) return result(errno);
            auto token = resources.keepFile(fd);
            if (token == 0) {
                close(fd);
                return result(ENOMEM);
            }
            return result(0, Value.object(descriptorObject(token, (mask & O_DIRECTORY) != 0)));
        case NativeOperation.close:
            auto descriptor = args.require(ValueKind.objectValue, "FileDescriptor").objectValue;
            args.done();
            if (requireProperty(descriptor, "borrowed", ValueKind.boolean).booleanValue)
                throw new YshTypeError("Borrowed FileDescriptor cannot be closed");
            auto token = descriptorToken(descriptor);
            auto fd = resources.file(token);
            if (fd == -1) return result(EBADF);
            if (close(fd) == -1) return result(errno);
            resources.files[token - 1] = -1;
            descriptor.properties.set("closed", Value.boolean(true));
            return result();
        case NativeOperation.fallocate:
            auto descriptor = args.require(ValueKind.objectValue, "FileDescriptor").objectValue;
            auto offset = args.require(ValueKind.integer, "Int offset").integerValue;
            auto length = args.require(ValueKind.integer, "Int length").integerValue;
            auto flags = args.keywordFlags("flags", ["keep-size"]);
            args.done();
            auto token = descriptorToken(descriptor);
            foreach (flag; flags) if (flag != "keep-size")
                throw new YshTypeError("Unknown fallocate flag " ~ flag);
            if (!flags.length) throw new YshTypeError("fallocate currently requires the 'keep-size' flag");
            auto fd = resources.file(token);
            if (fd == -1) return result(EBADF);
            off_t start, count;
            auto error = rangeChecked(offset, start);
            if (!error) error = rangeChecked(length, count);
            if (error) return result(error);
            version (linux) return result(fallocate(fd, FALLOC_FL_KEEP_SIZE, start, count) == -1 ? errno : 0);
            else return result(ENOTSUP);
        case NativeOperation.linkat:
            auto oldDirectory = args.require(ValueKind.objectValue, "FileDescriptor").objectValue;
            auto oldPath = args.require(ValueKind.stringValue, "Str path").stringValue;
            auto newDirectory = args.require(ValueKind.objectValue, "FileDescriptor").objectValue;
            auto newPath = args.require(ValueKind.stringValue, "Str path").stringValue;
            auto flags = args.keyword("followSymlink", Value.boolean(false)).booleanValue ? AT_SYMLINK_FOLLOW : 0;
            args.done();
            auto oldFd = resources.file(descriptorToken(oldDirectory), true);
            auto newFd = resources.file(descriptorToken(newDirectory), true);
            if (oldFd == -1 || newFd == -1) return result(EBADF);
            return result(linkat(oldFd, oldPath.toStringz, newFd, newPath.toStringz, flags) == -1 ? errno : 0);
        case NativeOperation.symlinkat:
            auto target = args.require(ValueKind.stringValue, "Str target").stringValue;
            auto directory = args.require(ValueKind.objectValue, "FileDescriptor").objectValue;
            auto path = args.require(ValueKind.stringValue, "Str path").stringValue;
            args.done();
            auto dirfd = resources.file(descriptorToken(directory), true);
            if (dirfd == -1) return result(EBADF);
            return result(symlinkat(target.toStringz, dirfd, path.toStringz) == -1 ? errno : 0);
        case NativeOperation.unlinkat:
            auto directory = args.require(ValueKind.objectValue, "FileDescriptor").objectValue;
            auto path = args.require(ValueKind.stringValue, "Str path").stringValue;
            auto flags = args.keyword("removeDirectory", Value.boolean(false)).booleanValue ? AT_REMOVEDIR : 0;
            args.done();
            auto dirfd = resources.file(descriptorToken(directory), true);
            if (dirfd == -1) return result(EBADF);
            return result(unlinkat(dirfd, path.toStringz, flags) == -1 ? errno : 0);
        case NativeOperation.mmap:
            auto length = args.require(ValueKind.integer, "Int length").integerValue;
            auto descriptor = args.optional(Value.nullValue());
            auto protection = args.keywordFlags("protection", ["read", "write"]);
            auto flags = args.keywordFlags("flags", ["private", "anonymous"]);
            auto offset = args.keyword("offset", Value.integer(0)).integerValue;
            args.done();
            int fileToken = -1;
            if (descriptor.kind != ValueKind.nullValue) {
                if (descriptor.kind != ValueKind.objectValue)
                    throw new YshTypeError("mmap file must be a FileDescriptor");
                fileToken = descriptorToken(descriptor.objectValue);
            }
            auto protect = protectionFlags(protection);
            auto mask = mappingFlags(flags);
            size_t size;
            off_t start;
            auto error = rangeChecked(length, size);
            if (!error) error = rangeChecked(offset, start);
            if (error) return result(error);
            int fd = -1;
            if (!(mask & MAP_ANON)) {
                fd = resources.file(fileToken);
                if (fd == -1) return result(EBADF);
            }
            auto address = mmap(null, size, protect, mask, fd, start);
            if (address == MAP_FAILED) return result(errno);
            auto token = resources.keepMapping(Mapping(cast(char*)address, size, protect, true));
            if (token == 0) {
                munmap(address, size);
                return result(ENOMEM);
            }
            return result(0, mappingObject(token, length));
        case NativeOperation.munmap:
            auto object = args.require(ValueKind.objectValue, "Mapping").objectValue;
            args.done();
            auto address = mappingAddress(object);
            auto mapping = resources.mapping(tokenOf(address, "Address"));
            if (mapping is null) return result(EINVAL);
            if (munmap(mapping.address, mapping.length) == -1) return result(errno);
            *mapping = Mapping.init;
            object.properties.set("active", Value.boolean(false));
            address.properties.set("valid", Value.boolean(false));
            return result();
        case NativeOperation.mprotect:
            auto object = args.require(ValueKind.objectValue, "Mapping").objectValue;
            auto flags = flagNames(args.require(ValueKind.list, "List protection"));
            args.done();
            auto token = tokenOf(mappingAddress(object), "Address");
            auto protect = protectionFlags(flags);
            auto mapping = resources.mapping(token);
            if (mapping is null) return result(EINVAL);
            if (mprotect(mapping.address, mapping.length, protect) == -1) return result(errno);
            mapping.protection = protect;
            return result();
        case NativeOperation.msync:
            auto object = args.require(ValueKind.objectValue, "Mapping").objectValue;
            auto flags = args.keywordFlags("flags", ["sync"]);
            args.done();
            auto token = tokenOf(mappingAddress(object), "Address");
            auto mask = syncFlags(flags);
            auto mapping = resources.mapping(token);
            if (mapping is null) return result(EINVAL);
            return result(msync(mapping.address, mapping.length, mask) == -1 ? errno : 0);
        case NativeOperation.readMapping:
            auto object = args.require(ValueKind.objectValue, "Mapping").objectValue;
            auto offset = args.require(ValueKind.integer, "Int offset").integerValue;
            auto length = args.require(ValueKind.integer, "Int length").integerValue;
            args.done();
            auto mapping = resources.mapping(tokenOf(mappingAddress(object), "Address"));
            if (mapping is null) return result(EINVAL);
            if (!(mapping.protection & PROT_READ)) return result(EACCES);
            size_t start, count;
            auto error = rangeChecked(offset, start);
            if (!error) error = rangeChecked(length, count);
            if (error) return result(error);
            if (start > mapping.length || count > mapping.length - start) return result(EINVAL);
            if (count > int.max) return result(EOVERFLOW);
            return result(0, Value.str(mapping.address[start .. start + count].idup));
        case NativeOperation.writeMapping:
            auto object = args.require(ValueKind.objectValue, "Mapping").objectValue;
            auto offset = args.require(ValueKind.integer, "Int offset").integerValue;
            auto data = args.require(ValueKind.stringValue, "Str data").stringValue;
            args.done();
            auto mapping = resources.mapping(tokenOf(mappingAddress(object), "Address"));
            if (mapping is null) return result(EINVAL);
            if (!(mapping.protection & PROT_WRITE)) return result(EACCES);
            size_t start;
            auto error = rangeChecked(offset, start);
            if (error) return result(error);
            if (start > mapping.length || data.length > mapping.length - start) return result(EINVAL);
            mapping.address[start .. start + data.length] = data[];
            return result();
        }
    }
}

Value nativeNamespace() {
    import std.traits : EnumMembers;
    auto resources = new Resources();
    auto methods = new YshDict();
    static foreach (operation; EnumMembers!NativeOperation)
        methods.set(__traits(identifier, operation), Value.builtin(new NativeMethod(operation, resources)));
    auto properties = new YshDict();
    properties.set("cwd", Value.object(descriptorObject(0, true, true)));
    return Value.object(new YshObject(new YshObject(null, methods), properties));
}

unittest {
    import std.stdio : File;
    import yshd.program : executeProgram;
    import yshd.state : Memory;
    auto mem = new Memory(File.tmpfile(), File.tmpfile());
    mem.options.set("ysh:all", true);
    executeProgram(`
        assert [native.mmap(0).error.name === 'EINVAL']
        assert [native.mmap(-1).error.name === 'EINVAL']
        assert [native.mmap(4096; flags=['shared']).error.name === 'EBADF']
        var mapping = native.mmap(4096).value
        var address = mapping.address
        assert [address.valid and mapping.active and mapping.length === 4096]
        assert [native.writeMapping(mapping, 4093, b'a\y00b').ok]
        assert [native.readMapping(mapping, 4093, 3).value === b'a\y00b']
        assert [native.readMapping(mapping, 4096, 0).ok]
        assert [native.readMapping(mapping, 4096, 1).error.name === 'EINVAL']
        assert [native.mprotect(mapping, ['read']).ok]
        assert [native.writeMapping(mapping, 0, 'bad').error.name === 'EACCES']
        assert [native.mprotect(mapping, ['none']).ok]
        assert [native.readMapping(mapping, 0, 1).error.name === 'EACCES']
        assert [native.munmap(mapping).ok]
        assert [not address.valid and not mapping.active]
        try { call native.munmap(mapping) }
        assert [_error.code === 3]
    `, mem);
}

unittest {
    import core.sys.posix.stdlib : mkdtemp;
    import std.file : mkdir, readText, rmdirRecurse, tempDir, write;
    import std.path : buildPath;
    import std.stdio : File;
    import yshd.program : executeProgram;
    import yshd.state : Memory;
    auto pattern = (buildPath(tempDir(), "grease-d-native-XXXXXX") ~ '\0').dup;
    auto tempPath = mkdtemp(pattern.ptr);
    assert(tempPath !is null);
    auto path = tempPath.fromStringz.idup;
    scope (exit) rmdirRecurse(path);
    auto original = buildPath(path, "original");
    write(original, new ubyte[4096]);
    mkdir(buildPath(path, "empty"));
    auto mem = new Memory(File.tmpfile(), File.tmpfile());
    mem.options.set("ysh:all", true);
    mem.setGlobal("path", Value.str(path));
    executeProgram(`
        var directory = native.openat(native.cwd, path; flags=['read-only', 'directory']).value
        assert [directory.directory and not directory.closed and directory.token > 0]
        assert [native.openat(directory, 'missing').error.name === 'ENOENT']
        assert [native.linkat(directory, 'original', directory, 'hard').ok]
        assert [native.symlinkat('hard', directory, 'sym').ok]
        assert [native.openat(directory, 'sym'; flags=['read-only', 'no-follow']).error.name === 'ELOOP']
        var file = native.openat(directory, 'sym'; flags=['read-write', 'close-on-exec']).value
        var mapping = native.mmap(4096, file; flags=['shared']).value
        assert [native.writeMapping(mapping, 1, 'XYZ').ok]
        assert [native.msync(mapping; flags=['sync']).ok]
        assert [native.close(file).ok and file.closed]
        assert [native.readMapping(mapping, 1, 3).value === 'XYZ']
        assert [native.munmap(mapping).ok]
        assert [native.unlinkat(directory, 'sym').ok]
        assert [native.unlinkat(directory, 'hard').ok]
        assert [native.unlinkat(directory, 'empty'; removeDirectory=true).ok]
        assert [native.close(directory).ok and directory.closed]
        try { call native.close(native.cwd) }
        assert [_error.code === 3 and not native.cwd.closed]
    `, mem);
    auto contents = readText(original);
    assert(contents.length == 4096 && contents[1 .. 4] == "XYZ");
}

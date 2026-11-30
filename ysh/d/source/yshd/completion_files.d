module yshd.completion_files;

import core.stdc.errno : errno;
import core.sys.posix.dirent : closedir, opendir, readdir;
import core.sys.posix.sys.stat : S_ISDIR, stat, stat_t;
import std.string : fromStringz, toStringz;

/// core/completion.py:FileSystemAction with add_slash disabled. Candidate
/// spelling follows os_path.split()/join() and is compared byte for byte.
string[] completionPaths(string prefix, bool directoriesOnly) {
    size_t slashEnd;
    foreach (index, character; prefix) {
        if (character == '\0') return null;
        if (character == '/') slashEnd = index + 1;
    }

    auto end = slashEnd;
    while (end && prefix[end - 1] == '/') --end;
    // Keep an all-slash dirname as written, but trim the trailing slashes
    // from any other dirname before joining its entries.
    auto directory = prefix[0 .. end ? end : slashEnd];
    auto stem = end ? directory ~ '/' : directory;
    auto namePrefix = prefix[stem.length .. $];

    auto stream = opendir(directory.length ? directory.toStringz() : ".".ptr);
    if (stream is null) return null;
    scope (exit) closedir(stream);

    string[] candidates;
    while (true) {
        errno = 0;
        auto entry = readdir(stream);
        if (entry is null) return errno ? null : candidates;

        auto name = entry.d_name.ptr.fromStringz();
        if (name == "." || name == ".." ||
                name.length < namePrefix.length || name[0 .. namePrefix.length] != namePrefix) continue;

        auto path = stem ~ name.idup;
        if (directoriesOnly) {
            stat_t details;
            if (stat(path.toStringz(), &details) || !S_ISDIR(details.st_mode)) continue;
        }
        candidates ~= path;
    }
}

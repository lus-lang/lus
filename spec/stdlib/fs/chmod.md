---
name: fs.chmod
module: fs
kind: function
since: 2.0.0
stability: unstable
pledges: ["fs:write"]
origin: lus
params:
  - name: path
    type: string
  - name: mode
    type: integer
returns: []
---

Sets the permission bits of the file or directory at `path` to `mode` and returns no values.

`mode` is an integer between 0 and 4095 (octal 7777) in the layout of the `mode` field of [`fs.stat`](/manual/api#fs.stat): the read, write, and execute bits of the owner, the group, and others, with the setuid, setgid, and sticky bits above them. `tonumber("755", 8)` gives the mode of the octal notation that `chmod` takes on the command line. A symbolic link is followed, so the call changes the mode of its target, as `chmod` does.

Windows keeps a read-only attribute in place of permission bits. There the call sets the attribute when `mode` leaves out the write bit of the owner (octal 200) and clears it otherwise. The other bits have no effect there. In the WebAssembly build, whose file system keeps no permissions, the call raises `"fs.chmod is unavailable in the WebAssembly build"` after the permission check.

Every failure raises an error. A `path` that does not exist raises `"cannot change mode of 'PATH': path does not exist"`. Any other failure raises `"cannot change mode of 'PATH': REASON"`, where the reason comes from the operating system, such as `Operation not permitted` for a file that another user owns. The system may also leave out bits that the caller may not set: Linux clears the setgid bit of a file whose group the caller does not belong to. macOS refuses the sticky bit on a file that is not a directory. FreeBSD gives a new file the group of its directory and refuses the setgid bit with `Permission denied` when the caller does not belong to that group. A `mode` that is not an integer raises a bad argument error. A `mode` outside the range raises `bad argument #2 to 'chmod' (mode out of range)`. The call requires `fs:write` for `path`, checked against the target of a link.

The following example makes a file read-only, then gives its owner write access again.

```lus
pledge("fs")
local path = os.tmpname()
local owner_write = tonumber("200", 8)
fs.chmod(path, tonumber("444", 8))
print(fs.stat(path).mode & owner_write ~= 0)  --> false
fs.chmod(path, tonumber("644", 8))
print(fs.stat(path).mode & owner_write ~= 0)  --> true
fs.remove(path)
```

A program that unpacks an archive restores the mode of each file it writes, which keeps the execute bit of a program.

```lus nocheck
fs.chmod(fs.path.join(root, entry.name), entry.mode)
```

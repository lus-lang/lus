---
name: fs.stat
module: fs
kind: function
since: 2.0.0
stability: unstable
pledges: ["fs:read"]
origin: lus
params:
  - name: path
    type: string
  - name: options
    type: table
    optional: true
returns: table
---

Returns a table that describes the file, directory, or link at `path`.

The table has four fields. `size` is the size in bytes as an integer. `modified` is the time of the last change to the contents, as a wall-clock `instant` of the `time` library. `kind` is `"file"`, `"directory"`, `"link"`, or `"other"` for a device, a socket, or a named pipe. `mode` is the permission bits as an integer between 0 and 4095 (octal 7777): the read, write, and execute bits of the owner, the group, and others, with the setuid, setgid, and sticky bits above them. [`fs.chmod`](/manual/api#fs.chmod) sets them.

Windows keeps a read-only attribute in place of permission bits, so there `mode` is octal 444 for a read-only entry and octal 666 for any other, with octal 111 added for a directory. The WebAssembly build reports the same values, which mark every entry of its file system as writable.

`options` is a table with one optional field, `follow`. With `follow` true, the default, a symbolic link is followed and the table describes its target, as the first result of [`fs.type`](/manual/api#fs.type) does, so `kind` is never `"link"`. With `follow` false the table describes the link itself, and `kind` is `"link"`.

Every failure raises an error. A `path` that does not exist, or a link whose target does not exist when `follow` is true, raises `"path 'PATH' does not exist"`, and any other failure raises `"cannot stat 'PATH': REASON"`. A `follow` that is not a boolean raises a bad argument error. The call requires `fs:read` for `path`.

The following example writes a file and reads its size, the age of its contents, and whether its owner may write it.

```lus
pledge("env", "fs")
local path = fs.path.join(os.getenv("TMPDIR") or "/tmp", "lus-stat-example.txt")
local f = io.open(path, "w")
f:write("hello")
f:close()
local info = fs.stat(path)
print(info.kind, info.size)  --> file  5
print((time.now() - info.modified):seconds() < 60)  --> true
print(info.mode & tonumber("200", 8) ~= 0)  --> true
fs.remove(path)
```

`string.format` with `%o` writes a mode in the octal notation of `ls -l` and `chmod`, such as `644`.

[`fs.type`](/manual/api#fs.type) tells files and directories apart without the other fields.

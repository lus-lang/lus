# Pledge

Pledge is the capability system of Lus. A script states the capabilities it needs, and every sensitive operation checks them. The script and command line syntax of 1.7 carries over unchanged. Lus 2.0 replaces the host and extension API with a declarative capability registry.

## Script syntax

The script syntax is the one documented on the [Permissions](/manual/permissions) page:

```lus
pledge("fs:read=/tmp/**")  -- grant a capability with a value
pledge("network")  -- grant a capability and all of its subcapabilities
pledge("~exec")  -- reject a capability permanently
pledge("seal")  -- forbid any further change
```

`pledge` accepts several strings in one call and returns one boolean per string, in order, which is `true` where that grant succeeded. A grant only adds access. A check passes when any grant of the permission or of its base permission covers the request, and a grant without a value covers every value, so the order of the grants never matters. Narrowing is done with a rejection or inside a coroutine. A coroutine starts with the permission set of its creator, and changes inside it stay local to it. On the command line, `-P` and `--pledge` grant capabilities before the script runs.

## Capabilities

A capability has a name, a list of subcapabilities, and a value kind. The value kind decides how a granted value such as `/tmp/**` matches a requested value such as `/tmp/a.txt`.

| Value kind | Granted value | Matching |
|---|---|---|
| `none` | no value allowed | presence of the grant |
| `path` | a path glob | both sides are made absolute and canonical, then matched as paths: `*` and `?` stay inside one component, and `**` spans `/` |
| `host` | `host[:port][/path-glob]`, with `*` allowed in the host, and an optional `http://` or `https://` in front | the scheme when the value has one, the host, the port, and the path are matched separately, the path as a path glob. A request path with a `.` or `..` segment matches no value with a path |
| `pattern` | a glob over an opaque string | the linear time glob matcher |
| `custom` | any string | a matcher function supplied at registration |
| `program` | a program name glob, or a path glob | a value without a separator matches the name of the program as written, and one with a separator matches the absolute path the name resolves to, canonical as for `path` |

The runtime registers its own capabilities through the same registry that extensions use: `fs` (with `read`, `write`, `exec`), `network` (with `tcp`, `udp`, `http`, `tls`, `server`, `unix`, `fd`), `exec`, `env`, `load`, `bytecode`, `debug`, `ffi`, `worker`, and `seal`.

`bytecode` gates the loading of a binary chunk by a script. Only the host grants it, on the command line or with `lus_grant`, and `pledge` returns `false` for it. Its grant sets no ceiling and leaves a fresh state fresh, so a script that runs under `-P bytecode` pledges its other permissions as it does without the option.

A part may have values of a kind of its own, which the `sub_kinds` field of a capability declares. `network:unix` has the `path` kind, except that a value that starts with `@` names an abstract socket address and matches as a `pattern`. `network:fd` has the `pattern` kind over the descriptor number. A grant of the base `network` with a value names hosts, so it covers neither part, while a grant of `network` without a value covers both.

`exec` has the `program` kind. `os.spawn` asks for the program it runs, so `pledge("exec=git")` lets a script run `git` and nothing else. `os.execute` and `io.popen` run a shell, which runs any program, so they need `exec` without a value. The kind is not part of the C interface, which registers the other kinds.

## Path values

A path value is an absolute path or a relative path, which resolves against the working directory. A relative value without a leading `./`, such as `data/**`, is read as `./data/**`. A granted value, up to its first wildcard, and a requested path resolve the same way. Each resolves to the realpath of its longest existing prefix followed by the components that do not exist yet, so a grant of `/tmp/new/**` made before `/tmp/new` exists matches a later request for `/tmp/new/x` on a system where `/tmp` is a link to `/private/tmp`. A path whose missing part holds `..` never matches, since the place it names depends on what is created later. Both sides then use `/` as their only separator.

On Windows a path value may also start with a drive (`C:\` or `C:/`), a UNC share (`\\server\share`), or a single separator, and `\` and `/` are both separators, so a value such as `D:\a\tests/fixtures/**` that joins a native directory with `/` is valid. A walk up the directory part stops at the drive or the share. Windows paths match without regard to ASCII case, because NTFS compares names that way by default. The resolved parts of both sides carry the case stored on disk, so the rule only decides components that do not exist yet. A non ASCII name that differs from the grant only in case is denied.

## Registering a capability

An extension module registers a capability from Zig or from C. The C form is:

```c
static const char *const fs_subs[] = { "read", "write", NULL };

lus_defcapability(L, &(lus_Capability){
  .name = "myfs",
  .subcapabilities = fs_subs,
  .kind = LUS_CAP_PATH,
});
```

A `LUS_CAP_CUSTOM` capability also supplies `.match`, a function that receives the granted value and the requested value and returns whether the grant covers the request. Registration happens once per state, before scripts run.

## Checking a capability

An operation checks a capability with one call:

```c
lus_require(L, "myfs:read", path);   /* raises the standard permission error */
if (lus_allowed(L, "myfs:read", path)) { ... }   /* returns a boolean */
```

A builtin written in Zig checks its capability with a call to `pledge.require` before it acts, and the `pledges` list of its page in the stdlib specification names the same capability.

The standard permission error is the string `permission "fs:read" denied for 'VALUE'`, or `permission "NAME" denied` for a check that names no value.

## Host policy

The embedding host controls the starting permission set of a state with `lus_grant`, `lus_reject`, and `lus_seal`. A host that wants interactive approval installs a request hook with `lus_onrequest`. When a script calls `pledge` for a capability the host has neither granted nor rejected, the hook decides, for example by asking the user.

## Representation

A permission set is an immutable persistent structure. Coroutines and workers share their creator's set and copy only the parts they change, so creating a coroutine never copies permissions. Canonical paths are computed once per grant, and requested paths are canonicalized once per check by a single shared path module.

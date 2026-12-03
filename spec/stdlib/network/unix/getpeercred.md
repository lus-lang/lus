---
name: "unix_socket:getpeercred"
module: network.unix
kind: function
since: 2.0.0
stability: unstable
origin: lus
receiver: unix_socket
returns:
  - name: pid
    type: integer
  - name: uid
    type: integer
  - name: gid
    type: integer
---

Returns the process id, the user id, and the group id of the process at the other end of a connected Unix socket.

The system records the credentials of each end when the connection is made, through SO_PEERCRED on Linux and through `getpeereid` and LOCAL_PEERPID on macOS, so a server learns who connected without trusting what the client sends. Message sockets from `accept`, `connect`, and `pair` have the same method.

On success the call returns three integers. A failure returns `nil` and an error object (see [`network.unix`](/manual/api#network.unix)). The method needs no permission. Windows raises `"getpeercred is not available on Windows"`.

The following POSIX example reads the credentials of the other end of a pair, which is the program itself.

```lus nocheck
pledge("network:unix")
local left, right = network.unix.pair()
local pid, uid, gid = left:getpeercred()
print(pid == os.pid(), math.type(uid), math.type(gid))  --> true  integer  integer
```

[`network.unix`](/manual/api#network.unix) lists the platforms of each feature.

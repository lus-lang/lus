---
name: network.unix.open
module: network.unix
kind: function
since: 2.0.0
stability: unstable
pledges: ["network:unix"]
origin: lus
params:
  - name: path
    type: string
    optional: true
  - name: options
    type: table
    optional: true
returns: unix_packet
---

Creates a Unix datagram socket, bound to `path` when it is given, and returns the socket.

`path` is the path of the socket file to create, or a name that starts with `@` for an abstract address on Linux. Without a path the socket has no name, so it sends datagrams and receives none, since no peer can address it. `options` is a table with one optional field, `mode`, the permission bits of the socket file as [`network.unix.bind`](/manual/api#network.unix.bind) describes them.

On success the call returns one message socket, which sends with [`sendto`](/manual/api#unix_packet:sendto) and receives with [`receive`](/manual/api#unix_packet:receive). The socket removes its socket file when it closes. A failure returns `nil` and an error object, such as one with the code `"address"` and the message `"cannot bind to PATH: Address already in use"`. A bound socket requires `network:unix` for `path`. A socket without a name requires any grant of `network:unix`. Windows raises `"datagram Unix sockets are not available on Windows"`.

The following POSIX example sends a datagram from a socket without a name, as a service sends its status to a service manager.

```lus nocheck
pledge("network:unix", "fs")
local path = os.tmpname() .. ".sock"
local manager <close> = network.unix.open(path)
local service <close> = network.unix.open()
service:sendto("READY=1", path)
local data, sender = manager:receive()
print(vector.tostring(data), sender)  --> READY=1  nil
```

[`network.unix`](/manual/api#network.unix) describes the permission of abstract addresses.

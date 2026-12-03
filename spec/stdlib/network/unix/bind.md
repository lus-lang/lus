---
name: network.unix.bind
module: network.unix
kind: function
since: 2.0.0
stability: unstable
pledges: ["network:unix"]
origin: lus
params:
  - name: path
    type: string
  - name: options
    type: table
    optional: true
returns: unix_server
---

Creates a socket file at `path`, listens on it, and returns the server.

`path` is the path of the socket file to create, or a name that starts with `@` for an abstract address on Linux. `options` is a table with three optional fields. `type` is `"stream"`, the default, or `"seqpacket"`. `mode` is the permission bits of the socket file as an integer from 0 through 4095, in the layout of [`fs.chmod`](/manual/api#fs.chmod). A process needs write permission on a socket file to connect to it. Without `mode` the file gets the bits that the umask of the process leaves. `backlog` is the number of connections that the system queues before `accept` takes them, which defaults to 128.

On success the call returns one server. Its `accept()` waits for the next connection and returns a Unix stream socket, or a message socket for a seqpacket server. The server removes its socket file when it closes. A failure returns `nil` and an error object (see [`network.unix`](/manual/api#network.unix)). A path where a file exists already has the code `"address"` and the message `"cannot bind to PATH: Address already in use"`, so a program that replaces a stale socket file removes it first with [`fs.remove`](/manual/api#fs.remove). A directory that does not exist has the code `"refused"` and the message `"cannot bind to PATH: No such file or directory"`. The type `"datagram"` raises a bad argument error, since a datagram socket binds with [`network.unix.open`](/manual/api#network.unix.open). A `mode` with an abstract address raises a bad argument error as well. The call requires `network:unix` for `path`.

On Linux the socket takes the mode before it creates the file, so the file never has more permission than `mode` gives. On macOS the file has the bits of the umask for the moment between its creation and the change of its mode.

The following example creates a socket file that only its owner can reach, then removes it by closing the server.

```lus
pledge("network:unix", "fs")
local path = os.tmpname() .. ".sock"
local server = network.unix.bind(path, { mode = tonumber("600", 8) })
print(server:getsockname() == path, fs.stat(path).kind)  --> true  other
server:close()
print((catch fs.stat(path)))  --> false
```

[`network.unix.connect`](/manual/api#network.unix.connect) connects to a server.

---
name: network.unix.connect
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
returns: unix_socket|unix_packet
---

Connects to the Unix socket at `path` and returns the connected socket.

`path` is the path of a socket file, or a name that starts with `@` for an abstract address on Linux. `options` is a table with two optional fields. `type` is `"stream"`, the default, `"seqpacket"`, or `"datagram"`, which must match the type of the socket at `path`. `timeout` is a number of seconds that bounds the connection and becomes the timeout of the socket, and a negative number or `nil` waits without limit.

On success the call returns a Unix stream socket for `"stream"`, and a message socket with a fixed peer for the other types. A failure returns `nil` and an error object (see [`network.unix`](/manual/api#network.unix)). A path where no socket exists has the code `"refused"` and the message `"cannot connect to PATH: No such file or directory"`. A path where no socket listens has the code `"refused"` and the message `"cannot connect to PATH: Connection refused"`. A server whose queue is full delays the connection until it has room. A timeout that runs out first has the code `"timeout"` and the message `"timeout while connecting to PATH"`. An empty path, a path with a zero byte, a path that is too long, an unknown type, and an unknown option raise a bad argument error. The call requires `network:unix` for `path`.

The following example connects to a server and reads the address that each end reports.

```lus
pledge("network:unix", "fs")
local path = os.tmpname() .. ".sock"
local server <close> = network.unix.bind(path)
local client <close> = network.unix.connect(path, { timeout = 5 })
local conn <close> = server:accept()
print(client:getpeername() == path, client:getsockname())  --> true  nil
```

[`network.unix.bind`](/manual/api#network.unix.bind) makes the socket that `connect` reaches.

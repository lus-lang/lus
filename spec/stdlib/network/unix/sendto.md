---
name: "unix_packet:sendto"
module: network.unix
kind: function
since: 2.0.0
stability: unstable
pledges: ["network:unix"]
origin: lus
receiver: unix_packet
params:
  - name: data
    type: string|vector
  - name: path
    type: string
  - name: fds
    type: table
    optional: true
returns: integer
---

Sends `data` as one datagram to the socket at `path` and returns the number of bytes sent.

`data` is a string or a vector. `path` is the path of a datagram socket, or a name that starts with `@` for an abstract address on Linux. `fds` is an optional array of at most 253 objects whose descriptors travel with the datagram, as [`unix_socket:sendfds`](/manual/api#unix_socket:sendfds) describes them.

On success the call returns the length of `data` in bytes. A failure returns `nil` and an error object (see [`network.unix`](/manual/api#network.unix)): a path where no socket exists has the code `"refused"` and the message `"sendto: No such file or directory"`. A destination whose queue is full makes the call try again every 5 milliseconds, since the system reports no change of that queue, and a timeout of the socket that runs out ends the call with the code `"timeout"` and the message `"sendto timeout"`. The call raises `"sendto: a seqpacket socket sends to its peer with send"` on a seqpacket socket. It requires `network:unix` for `path`, checked for every destination.

The following POSIX example sends a datagram between two bound sockets, whose receiver learns the path of the sender.

```lus nocheck
pledge("network:unix", "fs")
local base = os.tmpname()
local a <close> = network.unix.open(`$base.a`)
local b <close> = network.unix.open(`$base.b`)
a:sendto("hello", `$base.b`)
local data, sender = b:receive()
print(vector.tostring(data), sender == `$base.a`)  --> hello  true
```

[`unix_packet:receive`](/manual/api#unix_packet:receive) waits for a message.

---
name: "unix_packet:send"
module: network.unix
kind: function
since: 2.0.0
stability: unstable
origin: lus
receiver: unix_packet
params:
  - name: data
    type: string|vector
  - name: fds
    type: table
    optional: true
returns: integer
---

Sends `data` as one message to the peer of a message socket and returns the number of bytes sent.

The socket must have a fixed peer: a seqpacket socket, or a datagram socket from `connect`, `pair`, or [`network.fromfd`](/manual/api#network.fromfd). `data` is a string or a vector. `fds` is an optional array of at most 253 objects whose descriptors travel with the message, as [`unix_socket:sendfds`](/manual/api#unix_socket:sendfds) describes them.

On success the call returns the length of `data` in bytes. A failure returns `nil` and an error object (see [`network.unix`](/manual/api#network.unix)), such as one with the code `"io"` and the message `"send: Message too long"` for a message larger than the system takes. A wait for room in a full queue ends with the code `"timeout"` and the message `"send timeout"` when the timeout of the socket runs out. A socket without a peer raises `"send: the socket has no peer, so it sends with sendto"`. The method needs no permission.

The following example on Linux sends two messages over a seqpacket pair, which keeps them apart.

```lus nocheck
pledge("network:unix")
local left, right = network.unix.pair("seqpacket")
left:send("one")
left:send("two")
print(vector.tostring(right:receive()))  --> one
print(vector.tostring(right:receive()))  --> two
```

[`unix_packet:sendto`](/manual/api#unix_packet:sendto) sends a datagram to a path.

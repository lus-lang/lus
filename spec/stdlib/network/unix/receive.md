---
name: "unix_packet:receive"
module: network.unix
kind: function
since: 2.0.0
stability: unstable
origin: lus
receiver: unix_packet
params:
  - name: size
    type: integer
    optional: true
returns:
  - name: data
    type: vector
  - name: sender
    type: string|nil
  - name: fds
    type: table|nil
---

Waits for one message on a message socket and returns its data, the path of its sender, and the descriptors that came with it.

`size` is an optional integer from 1 through 1048576 (1 MiB) that defaults to 8192 (8 KiB). The call returns at most `size` bytes of the message and discards the rest of it. Any other size raises `"invalid receive size: N"`.

On success the call returns three values. The first is the data as a vector. The second is the path of the sending socket, `@` and its name for an abstract address, or `nil` for a sender without a name and for every message of a seqpacket socket. The third is an array of fd handles for the descriptors that came with the message, or `nil` when it carried none. A failure returns `nil` and an error object (see [`network.unix`](/manual/api#network.unix)). A timeout set with `settimeout` that runs out has the code `"timeout"` and the message `"receive timeout"`. A message that the call reads and does not return, because an error stops the call after the read, closes its descriptors. The method needs no permission.

The following POSIX example receives a socket with a datagram and talks over it.

```lus nocheck
pledge("network:unix")
local a, b = network.unix.pair("datagram")
local mine, theirs = network.unix.pair()
a:send("take this", { theirs })
theirs:close()
local data, sender, fds = b:receive()
print(vector.tostring(data), sender, #fds)  --> take this  nil  1
local got <close> = fds[1]:socket()
got:send("hi\n")
print(vector.tostring(mine:receive()))  --> hi
```

[`unix_packet:send`](/manual/api#unix_packet:send) and [`unix_packet:sendto`](/manual/api#unix_packet:sendto) send messages.

---
name: network.unix.pair
module: network.unix
kind: function
since: 2.0.0
stability: unstable
pledges: ["network:unix"]
origin: lus
params:
  - name: type
    type: string
    optional: true
returns:
  - name: first
    type: unix_socket|unix_packet
  - name: second
    type: unix_socket|unix_packet
---

Creates two Unix sockets connected to each other and returns both.

`type` is `"stream"`, the default, `"seqpacket"`, or `"datagram"`. The two sockets have no name and no socket file. What one sends, the other receives, so a pair connects a program with a child that receives one of its sockets through the `fds` option of [`os.spawn`](/manual/api#os.spawn).

On success the call returns two Unix stream sockets for `"stream"`, and two message sockets with a fixed peer for the other types. A failure of the system raises `"cannot create a socket pair: REASON"`. An unknown type raises a bad argument error. On every system other than Linux `"seqpacket"` raises `"seqpacket Unix sockets are only available on Linux"`. Windows raises `"network.unix.pair is not available on Windows"`. The call requires any grant of `network:unix`.

The following POSIX example passes a line between the two ends.

```lus nocheck
pledge("network:unix")
local left, right = network.unix.pair()
left:send("ping\n")
print(vector.tostring(right:receive()))  --> ping
left:close()
right:close()
```

[`unix_socket:sendfds`](/manual/api#unix_socket:sendfds) sends descriptors over a pair.

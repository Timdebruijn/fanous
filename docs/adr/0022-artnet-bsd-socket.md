# ADR-0022: Art-Net on one BSD socket read on the DMX queue

Status: Accepted · 2026-12-02 (written on the owner's decision of 2026-12-01; accepted by the owner on 2026-12-02, to be built after the 1.0 release: until then Art-Net stays on its Network.framework listener)

Amends ADR-0002 for Art-Net receive: its line "Network.framework forces a `DispatchQueue` for DMX" and its
consequence "a BSD socket thread replaces it for Art-Net/sACN only (new ADR)", which is DESIGN.md's risk R3 (§20). sACN
left Network.framework in B28 (DESIGN.md §6.5a) without an ADR of its own; this ADR records that precedent too, so
that once it is built no DMX receiver uses Network.framework. OSC is out of scope (see Consequences).

## Context

`dmxToPhoton` (DESIGN.md §13, `/metrics` `dmxToPhotonMsP50/P99`, the System screen's "DMX to photon ms") should
start when a DMX packet reaches the Mac. It started when the DMX queue ran the packet, so a packet that waited behind
a busy queue (a 64 KiB OSC bundle, a reader's copy) counted as on time and dmxP99 stayed green while control was
late (B311).

PR #526 fixed this for sACN. The sACN socket asks for `SO_TIMESTAMP_MONOTONIC`, `UDPSend.receive` reads the kernel's
receive time with `recvmsg`, and `DMXStore.receive(sacn:from:at:receivedAt:)` publishes it. Measured with a real
sACNView packet on loopback while the DMX queue was held for 100 ms (`sacnReceivedAtIsTheSocketsTime`):
`receivedAt` minus the send time was 105.3 ms before, and 0.34, 1.32 and 0.68 ms in three runs after.

Art-Net cannot get that time where it is received today:

- `ArtNetReceiver` (`Sources/FanousEngine/Net/DMXReceivers.swift`) makes an `NWListener` on UDP 6454
  (`NWParameters.udp`, `allowLocalEndpointReuse`) inside a `RecoveringListener` (B272). Each new remote address and
  port gets its own `NWConnection` ("flow"), adopted into `UDPFlows` (B268), started on the DMX queue and read with
  `receiveMessage`. The sender is `ArtNetReceiver.host(of:)`, the flow's remote host, made once per flow (B307).
  `DMXStore.receive(artnet:from:at:)` stamps `receivedAt = now`, the queue's time.
- PR #526 probed `NWProtocolIP.Options.shouldCalculateReceiveTime` on the listener's parameters: an accepted UDP
  flow's receive context carries no IP metadata (`protocolMetadata(definition: NWProtocolIP.definition)` is nil;
  127.0.0.1, macOS 27.2). Network.framework runs the completion on the DMX queue itself, so a stamp taken at the
  callback's entry is the queue's time again.
- ArtPoll and ArtAddress are answered by `ArtNetReceiver.reply(to:)`: one `ArtPollReply` per group of four ports
  (`ArtPollReply.replies`), sent with `NWConnection.send` on the flow the request came in on. That is unicast from
  port 6454 to the poller's own source address and port.

The flows have costs of their own, measured or read in the code:

- One connected socket and one descriptor per sender address and port (B252's `lsof` on the OSC listener: `*:P` plus
  one `local->peer` socket per flow), with `UDPFlows` to sweep idle flows and cap them (1024, ceiling 4096) so a sender
  that changes source port cannot use up the descriptors.
- B252 measured on the OSC listener, which has the same structure: when two flows start at once, 1 to 5 datagrams of
  one flow came out of the other flow's receive callback, and the engine took them as that flow's sender. For
  Art-Net (not measured), a frame of console X delivered on host Y's flow passes Y's sequence gate and Y's subnet
  filter, sets the universe's last source to Y, and an ArtPoll delivered that way is answered to Y. The cause is
  inside Network.framework and not established.
- Probed for this ADR (loopback, macOS 27.2.1, a scratch program, not committed): the listener accepts IPv6 senders
  too (a datagram from `::1` made a flow), and an IPv4 sender's host is the dotted quad (`127.0.0.1`), which is what
  `host(of:)` hands the store.

The sACN receiver (`SACNReceiver`, same file) is the precedent in this codebase. It has one IPv4 socket from
`UDPSend.bound` (`SO_REUSEADDR` and `SO_REUSEPORT`, `SO_RCVBUF` 4 MB, bound on `INADDR_ANY`, `O_NONBLOCK`), with
`SO_TIMESTAMP_MONOTONIC` set. A `DispatchSourceRead` on the DMX queue calls `read()`, which drains at most 256
datagrams per event (`drainLimit`). The receive buffer, the control buffer and the sender's text are reused from
packet to packet (`senders`, at most 64, B307). A port that is held exclusively fails the bind: the receiver keeps why
(`failure`, readiness) and binds again after 1, 2, 4, then every 5 s (`open()`, B355), as `RecoveringListener` does.
Everything runs on the DMX queue, with no lock on the read and no Swift Concurrency. The sync receiver (B317) reads the
same way. The installed engine has received sACN on this path since B28.

## Decision (to be built after 1.0)

1. **Art-Net is received on one IPv4 UDP socket**, bound to `INADDR_ANY:6454` with `SO_REUSEADDR` and `SO_REUSEPORT`
   (as the listener shares the port today, B167), `O_NONBLOCK` and a 4 MB receive buffer, made by `UDPSend.bound` as
   sACN's is.
2. **It is read by a `DispatchSourceRead` on the DMX queue**, as sACN and sync are. There is no dedicated thread and no
   kqueue loop of our own. The store's universe state belongs to the DMX queue. A thread would need a ring and a wake
   to hand each packet over, and it would still wait for the same queue. The wait is what B311 is about, and the
   kernel's time stamp counts it whichever thread reads. ADR-0002 kept a thread in reserve for the case that queue
   delivery proved too jittery for DMX. Nobody has measured that, and this ADR does not claim it.
3. **The read is the same as sACN's**: `recvmsg` with a reused buffer and control buffer, at most 256 datagrams per
   event, and the sender's text from a reused table keyed by `in_addr`. The socket sets `SO_TIMESTAMP_MONOTONIC`, and
   `DMXStore.receive(artnet:from:at:receivedAt:)` gets the kernel's time as `receivedAt`, the start of `dmxToPhoton`,
   as sACN does since PR #526. `now`, the queue's time, still stamps everything else: loss timeouts, last-seen, the
   B306 owner and standby rule, and the AcCancelMerge lapse.
4. **The sender is the datagram's own source address** from `recvmsg`, not a flow's. Art-Net identity stays (address,
   Physical) (`ArtNetUniverseState`, B306). The text stays the dotted quad the store gets today.
5. **ArtPoll and ArtAddress are answered from the same socket** with `sendto` to the request's source address and
   port. That keeps the same source port (6454), the same destination and the same bytes as the flow's reply now.
   The send never blocks (B123): a reply the kernel cannot take at once is dropped and counted. The reply's IP and MAC
   follow whatever `reply` computes when this is built (today the first interface; B166's PR #592 picks the interface
   on the poller's subnet from the same source address, which the socket gives too).
6. **Bind failures are retried as sACN's are**: kept as `failure` for readiness `artnetport`, with retries after 1, 2,
   4, then every 5 s. The socket lifecycle (bind, retry with backoff, time stamp, read source, drain, sender table) is
   taken out of `SACNReceiver` into one piece both receivers use, not copied. Art-Net needs no path monitor and no
   memberships: a socket on `INADDR_ANY` receives on an interface that comes up after the engine started.
7. **The parsers do not change.** `ArtNet.parse` gets `Array(buffer[0..<count])`, as `SACN.parse` does in
   `SACNReceiver.read()`. The packet's own arrays stay as B307 left them.

## Alternatives considered

- **Keep Network.framework and stamp at the callback's entry.** Network.framework runs `receiveMessage`'s completion
  on the queue the connection was started on, which is the DMX queue. A stamp at its entry is taken after the wait,
  so a held queue still reads as on time. That is the defect itself, so it buys nothing.
- **`SO_TIMESTAMP` on the listener's own socket.** Not reachable: `NWListener` and `NWConnection` expose no
  descriptor, and the IP metadata that would carry a receive time is nil on an accepted UDP flow (PR #526's probe).
- **Keep the listener only for ArtPoll and add a socket for ArtDmx.** Two receivers on 6454 with `SO_REUSEPORT`
  would both get every broadcast, and a unicast would reach only one of them. So the work is not split, it is doubled
  or lost.
- **A dedicated thread with a blocking `recvmsg` or its own kqueue.** See decision 2. It is a hand-off and more code,
  and the metric would be no better. It stays ADR-0002's reserve if queue delivery is ever measured as too jittery.
- **One socket for Art-Net and OSC together.** OSC is dual-stack, keeps IPv6 scopes for feedback, needs 64 KiB
  datagrams and has TCP beside it (B252's fix direction lists these). That is another subject.

## Consequences

- `dmxToPhoton` means the same for Art-Net as for sACN: from the network stack to the scheduled presentation. DESIGN
  §13, the System screen row, the glossary and `/metrics` stop distinguishing the two. The build PR changes those
  texts.
- One descriptor for Art-Net instead of one per sender. `UDPFlows` and `RecoveringListener` stay for OSC (and
  `RecoveringListener` for HTTPS and CITP). Art-Net stops using them, and `UDPFlowTests`' two Art-Net cases go,
  replaced by a check that 100 senders leave one socket.
- B252 cannot happen for Art-Net: the kernel's socket queue gives arrival order and each datagram carries its own
  source. B252 itself (OSC) stays open.
- B272 (listener recovery): the same outcome (a held port is retried and readiness warns) with the sACN mechanism.
  The readiness detail changes from Network.framework's error text ("POSIXErrorCode(rawValue: 48): Address already in
  use, trying again") to `strerror`'s ("Address already in use, trying again"), as sACN's reads. "Waiting for a usable
  network" no longer occurs for Art-Net, because a bind on `INADDR_ANY` needs no network. The log lines the guide
  quotes ("Art-Net listener failed; trying again", "Art-Net listening") are kept word for word. The readiness table
  in `docs/user/reference/readiness.md` loses the "waiting" detail for this item.
- B166: unaffected in kind. PR #592's choice by the poller's address works the same. The socket can later read the
  arrival interface per datagram (`IP_RECVPKTINFO`), which would answer B166's trigger cell ("the interface the
  ArtPoll arrived on") exactly, and DESIGN §6.5a's "per-packet receive interface (not built)" for the interface
  filter. That needs `UDPSend.receive` to walk the control messages instead of reading the first one, and it is a
  separate PR after the owner's go, not part of this migration.
- IPv6 Art-Net senders are no longer heard. Art-Net is IPv4: its packets carry 4-byte addresses.
- A second program on 6454 on the same Mac (a visualiser, QLC+'s input, a second Fanous) with `SO_REUSEPORT`: both
  get every broadcast, and each unicast datagram goes to one socket. Probed on loopback, macOS 27.2.1, two
  `SO_REUSEPORT` sockets: the first bound got all 30 unicast datagrams from 30 new senders, in three rounds. With the
  listener today, a sender whose flow exists keeps reaching Fanous after another program binds, and a new sender's
  datagrams reach the other program (probed the same way). So with the socket, the engine keeps unicast while it
  was bound first (it starts at login), and loses all of it while it was bound second. A program without
  `SO_REUSEPORT` fails the bind in both designs (probed). DESIGN §6.5a and `SACNReceiver`'s comment say that unicast
  goes to "the later one". That disagrees with this probe, and the build PR settles it on an interface address (see
  below).
- Local Network privacy and entitlements: no change expected. The engine is not sandboxed
  (`scripts/entitlements.plist`) and Art-Net uses no multicast. On current macOS the Local Network permission covers
  BSD sockets as well as Network.framework, and the sACN socket already receives under Fanous's grant. A scratch
  binary without that grant received nothing on the Mac's own Wi-Fi address while it received on loopback. The cause
  was not established, and the owner's check below covers it.
- `--no-network` test instances have no Art-Net receiver (`Engine.swift`), before and after. The receiver's tests run
  the real socket on loopback on a port the kernel picks (port 0), as now.
- OSC is out of scope. It keeps its `NWListener`s, its flows and B252.
- ADR-0002 gets an amendment pointing here once it is built. DESIGN.md's thread table (§2.2, "DMX:
  Network.framework requires a queue") and risk R3 change in the build PR.

## Migration (each step leaves main shippable)

1. **Extract the socket receiver from `SACNReceiver`**: bind, retry and backoff, time stamp, read source, drain and
   sender table. No change in behaviour. The check is that sACN's tests pass unchanged
   (`UniverseSettingsEngineTests`, `SyncReceiverTests` for `UDPSend`, `UDPSendTests`, `DMXQueueTests`).
2. **Art-Net on that receiver, with `receivedAt`, and the `NWListener` path removed in the same PR.** No runtime
   fallback: a listener kept beside the socket would share 6454 and split unicast, and a setting to choose between
   them would keep both paths and their tests alive for a release. The fallback is reverting that one PR. Release
   candidates are built from main often (rc.5 to rc.19 in November), so a revert reaches a show machine about as fast
   as a documented setting would. The PR updates the guide (readiness detail, System screen row, glossary) and DESIGN (§2.2 table, §6.5,
   §13, R3), and adds the ADR-0002 amendment.
3. **Optional, its own PR, after the owner's go**: the arrival interface per datagram (`IP_RECVPKTINFO`) for the
   ArtPollReply address and the interface filter.

## How it will be measured

- The held-queue measurement of PR #526 for Art-Net: a real ArtDmx frame
  (`Tests/Fixtures/captures/artnet/qlcplus-universe1-000.bin`) on loopback with the DMX queue held 100 ms. The
  expected `receivedAt` minus the send time is about 105 ms on the old code (the test fails) and under the same 80 ms
  bound on the new one. The PR reports the numbers of three runs.
- The QLC+ captures replayed to the new receiver over loopback (`qlcplus-universe1-*`, `qlcplus-poll-*`). The test
  checks that the store's values are the same as through the listener, and that the ArtPollReply to the real QLC+
  ArtPoll matches, byte for byte, the reply `ArtPollReply.replies` builds for the same universes and address,
  arriving from port 6454 at the poller's source port.
- The held-port recovery (`ListenerRecoveryTests.aFailedArtNetListenerListensAgainOnItsPort`,
  `artNetListenerFailureIsKeptAndReadinessWarns`) against the new receiver.
- Descriptors: 100 senders of one frame each leave exactly one socket on the port (`lsof` count, as `UDPFlowTests`
  counts flows now).
- Attribution: a burst from one socket while new senders send their first datagram. Every frame reaches the store
  with its own sender, on loopback. On the old code this has not been measured for Art-Net. If that is wanted, it needs a
  quiet Mac or a second host, as B252 says.
- On an interface address, not loopback, with a second `SO_REUSEPORT` program bound before and after the engine:
  which socket gets unicast. This settles the DESIGN §6.5a sentence.

## What the owner checks on real hardware

- A console's ArtPoll discovery still finds the Mac: the node list shows Fanous with the show adapter's address (and,
  with PR #592, the Mac's MAC). Run it with a desk that polls by broadcast (2.x or 10.x directed, or
  255.255.255.255) and one that polls by unicast.
- A broadcast desk and a unicast desk each move a layer, and System's "DMX to photon ms" shows plausible values.
- Two consoles on one universe: the owner and standby texts (B306) name the right addresses, and AcCancelMerge from
  the backup hands it control.
- A show adapter plugged in after the engine started: Art-Net arrives without a restart.
- A visualiser or second Art-Net program on the Mac, started after the engine: both get broadcast, and the engine
  keeps unicast.
- On a fresh user account (RELEASE §6): the Local Network prompt appears on the first Art-Net receive, and on an
  existing install the grant carries over with no new prompt.

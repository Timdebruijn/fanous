# ADR-0002: Threading model

Status: Accepted · 2026-10-22

## Context
Frame-exact output and sub-frame DMX latency do not tolerate scheduler
surprises. Swift Concurrency gives no control over which thread runs when,
and actors/async hops allocate and can be delayed by unrelated work.

## Decision
- Render (compositor + one thread per output display), decode (one per
  layer + a HAP chunk pool), DMX receive/resolve, audio and timecode run on
  dedicated `Thread`s or dedicated serial queues at `.userInteractive` /
  real-time priority. Network.framework forces a `DispatchQueue` for DMX; it
  is a dedicated serial queue and nothing else runs on it.
- Hand-off between domains: SPSC rings and triple buffers with
  acquire/release atomics; immutable config snapshots swapped by pointer.
  No locks on the render or DMX path. Control (project model, commands) is
  a single serial queue and the only place that allocates freely.
- Steady state: zero heap allocations on the compositor thread, verified by
  a test (`malloc_zone_statistics` over 1 000 frames). Restated by the
  2026-10-29 amendment below.
- Swift 6 language mode everywhere. The ring/triple-buffer types are the
  only `@unchecked Sendable` and carry a comment naming the invariant.
- Swift Concurrency is allowed on the Control/network side where it does not
  touch render data directly (e.g. ingest job orchestration), but not in
  `FanousCore` protocol parsers (they are called from the DMX queue).

## Consequences
+ Deterministic latency; instrumentation can attribute every microsecond.
− More code than actors; the ring types need careful review and tests.
− If Network.framework's queue delivery proves too jittery for DMX, a BSD
  socket thread replaces it for Art-Net/sACN only (new ADR).

## Amendment 2026-10-28 (B71): one bounded lock for non-render parameter readers

The parameter triple buffer has one reader, the compositor. CITP layer status and
secondary displays read the parameters too. When they called the reader side
themselves, they could hand the writer the slot the compositor was drawing from.
They now read a copy of each published snapshot, kept behind one lock. This is
the only lock a render or DMX thread waits on; the compositor's other `Mutex`es
are try-locks (`withLockIfAvailable`):

- `Mutex` from the `Synchronization` module (`os_unfair_lock`, which donates
  priority to the holder).
- Critical section: a fixed-size copy of the snapshot, with no allocation
  (readers reserve their arrays before taking it). About 0.4 µs for
  32 layers and 8 outputs in a release build.
- Taken by the DMX writer once per published snapshot, by CITP at 4 Hz, and by
  each Output-N thread once per frame.
- The compositor thread never takes it. It reads the triple buffer with
  `read()` once per tick, and the preview tap uses `current()`, both lock-free.

## Amendment 2026-10-29 (B97): what "zero allocations" covers

`malloc_zone_statistics` counts the whole process, not the compositor thread.
Since B89 the count comes from a `malloc_logger` hook (`MallocCounter`) that
counts only the measured thread. Since B97 the benchmark counts the compositor
thread with the same hook, and with GPU work that count is not 0. The rule is
now:

- **The tick's own work allocates 0** in steady state. `scripts/check-mallocs.sh`
  checks it in an optimised build, without GPU encoding.
- **Metal API objects add allocations on every tick**, and the Metal 3 API
  cannot avoid them: 2 per `makeCommandBuffer()`, 2 for the first
  `makeRenderCommandEncoder(descriptor:)` and 3 for each further one, and 1 per
  `addCompletedHandler`.
- **Our completion closure adds 2.** B105 tracks removing it.

The minimum is 7 per tick (headless, one canvas, no output pass, no previews).
DESIGN.md §4.6 lists what each feature adds.

## Amendment 2026-10-29 (B105): completion bookkeeping on the compositor thread

The compositor registers no completion handler any more (it cost 1 for
`addCompletedHandler` and 2 for its closure per tick). It keeps each committed
command buffer in a fixed ring of 8, and later ticks poll their status and book
GPU time, late flags and the counters on the compositor thread, with 0
allocations. The minimum is now 4 per tick (headless, one canvas, no output
pass, no previews).

When the ring is full (the GPU 8 ticks behind), the compositor thread blocks in
`waitUntilCompleted` on the oldest buffer, and `/metrics` counts it as
`completionWaits`. Only headless or offscreen ticking can get there: the
display paths cap at 3 drawables in flight, except for a display driver's
ticks that got no drawable (B275), which commit too, so in a GPU hang the
master's thread blocks here after 8 of them, not in `nextDrawable()`, and its
`stop()` join can time out.

## Amendment 2026-10-29 (B113): a driver's stop joins its thread

Every driver's `stop()` waits (≤ 1 s) for its thread to exit and returns false
when it did not. `PacedThread` (headless, drawable loop, secondary displays)
already did; `DisplayLinkDriver` now signals at thread exit too, after its run
loop returns, which happens only between callouts, so the tick in flight has
finished. The 50 ms sleep that stood in for this join (and, by luck, for the
GPU completions below) is gone.

Shutdown order: join every driver that ticks the compositor, drain the render
queue's completed handlers, then stop the Syphon canvas server. Its
`publishFrameTexture:` reads the server's renderer without retaining it, and
each publish adds a completed handler that uses the server's connection manager
and surface on Metal's completion thread, up to 8 buffers after the tick;
`stop()` releases all three without a lock. The drain commits an empty command
buffer on `context.queue` and waits (≤ 1 s) for its completed handler, which
runs after those of the buffers committed before it (a buffer's completed
status does not say that earlier handlers have run; the order is checked by a
test that holds one). `RenderService.stop()` stops the server only when its
drivers joined and the drain finished; otherwise it logs and leaves the server
running (it goes with the process). After a failed join the rest of its stop
(loader, layer sources, window, `setLayers([])`) still runs under the tick that
may be in flight, as before; only `fanous-bench` reaches this. With managed outputs the `OutputCoordinator` owns the
drivers: `coordinator.stop()` comes first and logs a driver that did not join.
`Engine.stop()` calls only `coordinator.stop()` today; the canvas server goes
with the process.

## Amendment 2026-10-30 (B73 step 2a): live-source slots are blocking locks

The B71 amendment calls its lock the only one a render thread waits on. Live
sources are the exception, before and after this step. Syphon's `FrameSlot` and
`CaptureInput`'s frame slot are each a `Mutex` taken with a blocking
`withLock` by the compositor's one `latestFrame` read per layer per tick. Their
critical sections only move references: the newest frame, and for a capture
device its ring of three taken frames. A released buffer is let go after the
lock. Neither allocates. The other side is one producer thread (Syphon's frame
notification, the capture queue, `.userInteractive`), which holds the lock for
the same few reference moves per frame.

## Amendment 2026-10-30 (B123): a stop's join never waits on the network

A `stop()` that joins a queue or thread with `queue.sync` (or a semaphore)
must not find that queue blocked on the network. The raw BSD UDP senders (the
CITP PLoc beacon, the sync sender) use `O_NONBLOCK` sockets: a datagram the
kernel cannot take at once is dropped and counted, never waited for. A blocking
`sendto` on the CITP queue kept `Engine.stop()` in `citp.stop()` for good, so
SIGTERM did not exit. Network.framework sends are asynchronous already; their
completion handlers must not block the queue they run on.

## Amendment 2026-11-25 (B285, B286): readers off the DMX queue, a GO off Control

**B285, the DMX queue.** "Nothing else runs on it" covers the readers that
`queue.sync` onto the DMX queue from their own threads: the live feed (10 Hz),
OSC feedback (20 Hz), the DMX monitor (20 Hz per universe watched), MIDI pickup
and readiness. Inside the sync they copy and nothing more; formatting, lookups
of the system (`getifaddrs`) and anything that grows with what a client asks
for happen outside it. The live snapshot formatted every parameter of every
fixture inside the sync: 1.0 ms at the limits (32 layers, 8 outputs, every
parameter held), in an optimised build. It now copies the resolved values there
(35 µs) and formats after, `GET /api/live` (no role) is served from the feed's
last snapshot, and the DMX monitor looks each universe up once per tick, also
one never received. The DMX queue does not push a copy to the readers itself:
the copy costs the queue the same time either way, and pushing it would add a
lock and allocations on the queue.

**B286, Control.** Control stays the one serial queue for the project model
and the commands that change it. Work that grows with the project and changes
nothing leaves it: a welcome or snapshot copies the documents there and is
redacted and encoded off it, one at a time on a serial queue of its own
(`queue.sync` from the connection, so at the connection's QoS), so 20 clients
joining take one core as they did on Control (68 ms for a 1.6 MB welcome of a
large show, optimised build, on a loaded Mac), and `project.snapshot` writes
its version file on the caller's thread (the versions' lock orders the writes). `cue.go`, `cue.back`
and `cue.goto` from OSC and MIDI run on the engine's command queue without
Control: they read no project, and the cue runner's own serial queue keeps them
after a list change that was acknowledged before them. A GO sent while 20
clients joined waited 1.4 s on Control before; now 0.004 ms from OSC or MIDI
and 0.05 ms from another client's WebSocket (its `execute` still takes
Control, behind the welcomes' copies only). A WebSocket GO from a client whose
own snapshot is being encoded waits for it, behind the welcomes queued ahead of
it on the encoding queue: no longer than on Control before.

## Amendment 2026-12-01 (B309): the output path tries its locks

The output pass read three things behind a blocking `withLock` on every frame
of every render thread that draws a display (the compositor, each secondary
display, an output preview): the compositor's output set, the test pattern
leases (`PatternLeases`) and the edit overlay's lines (`EditOverlay`). Their
writers are on Control and the main actor, and an edit can free a set's or a
lease's Metal buffers while it holds the lock. All three are now try-locks: on
a busy lock the thread draws the set, pattern or lines it read last (kept on
the compositor or on the plan, written by the one thread that renders the
plan's set). A replaced set is released on the render thread at its next
successful try, after the unlock; the coordinator clears the compositor's
last set only after every join succeeded, so the next driver does not draw
it. A driver that did not join is kept as a stray and asked again, without
waiting, at each later forget; while one still runs, the set is kept and an
error logged (the next driver may then draw it on a busy lock), and a canvas
reconfigure is refused. The next driver still starts (B276): `Compositor.tick`
admits one thread at a time with a compare-exchange that never waits, so while
a stray is inside a tick the later driver's ticks are skipped and counted
(`overlappingTicks`), and a tick whose target is a whole interval or more behind
the last one (a stray's late tick) is skipped too (`staleTargets`). A recompiled plan starts with
the pattern and overlay lines its predecessor read.

Besides B71's parameter copy (each secondary display, every frame) and B73's
live-source slots, two blocking locks stay on the render path. The vendored
Syphon server's `@synchronized(self)` in `prepareToDrawFrameOfSize`, which
`publishFrameTexture` takes on every tick while a Syphon client is attached.
And a new output set's `previous`, which the thread that renders the set
takes once, on its first frame, to carry Freeze across an edit (B111). The other side only retains or clears the reference.
It cannot be a try-lock: a busy lock would hold the frozen output afresh, with
a different picture. It is taken once per set, not per frame. Locks inside
Metal, CoreVideo's pixel buffer pools and texture caches are outside this
census.

The preview path takes no blocking lock on a tick either. `PreviewHub` walks
the active streamer list the tick took last (a try-lock; a replaced list is
released after the unlock), and `wantsFrames`, `wantsH264` and the
thumbnails' `hasSubscribers` read subscriber counts that the subscribes and
unsubscribes store under the subscribers' lock. A streamer a rebuild replaces
or the hub releases closes its encoder session on its own queue, so the tick's
list never holds the last reference to a live session. The thumbnails'
`subscribe` still sends its `sub` reply under that lock (B94: the reply is
queued before the first frame), which no render thread takes now.

## Amendment 2026-12-01 (B315): Freeze's copies come from a pool

Engaging Freeze made a canvas-sized texture on the render thread that drew the
output and, when Metal refused it, played the output live while the console
showed Freeze. The copies now come from `FreezePool`: one spare per canvas
made with the canvases, taken by the render thread at engage and made again by
the media loader. Its `Mutex` is an exception to the B309 amendment's list of
blocking locks on the render path and to "the preview path takes no blocking
lock on a tick". Render threads take it when Freeze engages or ends, every
frame while a frozen plan has no copy yet (`missed` or `pending`, retried),
and in the output preview's tap on those same occasions. The critical
sections move references and read a command buffer's status. A released
newest copy is parked for the loader, and the loader allocates and frees its
textures and the finished copying buffers outside the lock, as it does a
superseded newest copy still counted; older copies are released by their
holders.

## Amendment 2026-12-01 (B314): one uniform set per buffer in flight

The B105 ring keeps up to 8 committed buffers in flight, but the layer, output
and mapped uniforms rotated through 3 shared buffers: under GPU load a headless
or offscreen tick rewrote the uniforms of the buffer three ticks back before
the GPU had read them. They now come in 9 sets, taken in turn with every commit,
so a set is written again only after the tick that waits for the oldest of the
8 has made sure its last reader completed. The ring and its wait stay as they
were (a bound of 2 was measured and made the tick wait at GPU times far below
the tick). An output or layer preview rotates its uniforms over its own cap of
4 frames on the GPU.

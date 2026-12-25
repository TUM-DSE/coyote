V80 R5 co-processor provider
===========================

The optional ``EN_V80_R5_PROVIDER`` shell component binds the V80 R5-0
hardware platform to one processor-neutral logical co-processor port. It is
implemented as a polling backend and is disabled by default. The initial
configuration requires V80, one application region, one logical port, one
registered R5 endpoint descriptor, and ``EN_UCLK=0`` so the initial logical
interfaces share the shell clock.

The application contract remains the generic 512-bit packet streams, 64-bit
4-KiB selected-provider AXI-Lite aperture, neutral status, and nonzero binding
generation described in :doc:`coprocessor-ports`. No CIPS port, R5 address,
32-bit width, or firmware transport appears in application RTL.

Backend
-------

R5 reaches the backend through a 64-KiB window at ``0x80010000``. The static
block design converts CIPS ``M_AXI_LPD`` to 32-bit AXI-Lite and exports it
across the static/shell boundary. A second shell clock converter moves the
register path from the static ``xclk`` domain to the co-processor gateway's
``aclk`` domain. Both crossings use Versal-supported SmartConnect CDC rather
than the unsupported discrete AXI Clock Converter IP.

The shell-resident backend owns four complete-packet slots in each direction.
Packets contain one to 64 canonical beats and retain every ``tdata``, ``tkeep``,
``tid``, and ``tlast`` bit. Application ingress is private until a valid final
beat commits the complete packet. Firmware transmit data is private until all
32-bit words and metadata have been written and a generation-qualified token
commit succeeds. Queue full is ordinary backpressure.

The CPU register protocol provides discovery, firmware identity publication,
generation acknowledgement, immutable receive-head and private transmit-stage
windows, queue tokens, quiesce/fault status, and a one-outstanding 64-bit
selected-application MMIO proxy. AXI-Lite address and data channels are handled
independently. Invalid addresses terminate with ``DECERR``; expected empty,
full, token, or generation races return a command result without causing an R5
data abort.

Direct accelerator window
-------------------------

The optional ``EN_RPU_DIRECT_CTRL=1`` option (requires ``EN_V80_R5_PLATFORM=1``
and ``EN_V80_R5_PROVIDER=1``) adds an 8-KiB window at ``0x80020000`` that reaches
the accelerator's coprocessor MMIO port directly, without the provider mailbox.
The first 4 KiB hold a port identity (``+0x0``, ``+0x4``) and a scratch register
(``+0x8``); the second 4 KiB map the accelerator 1:1 (``0x80021000`` is accelerator
offset ``0x000``). One 32-bit R5 access is one 64-bit accelerator access. Other
addresses answer DECERR. The mailbox stays available and shares the port.

Lifecycle
---------

Management explicitly binds endpoint 1 through the co-processor control window
at shell offset ``0x2000``. The stream pair and MMIO aperture move together.
The provider cannot auto-bind itself. ``RegisterCoprocessorControlIo`` implements
the typed command/token protocol with a fixed polling bound. Its production
``ResidentServiceCoprocessorRegisterIo`` backend uses the kernel-validated
``cResidentServiceControl`` aperture; tests inject the same bounded register
interface without a device.

The shell discovery registers describe the entire privileged resident-control
aperture, not the presence of an external dynamic service. With only the R5
provider, that aperture has absolute base ``0x2000`` and size ``0x1000``. With
both external control and the provider, it has base ``0x1000`` and size
``0x2000``; external control occupies its first page. External-service metadata
remains disabled when no external service is registered.

``cResidentServiceControl`` operations use offsets relative to the discovered
aperture; the driver adds its base and retains its privilege and bounds checks.
Pass an explicit ``window_offset`` to ``ResidentServiceCoprocessorRegisterIo``:
``0`` for provider-only, or ``0x1000`` for combined control. The legacy default
``0x2000`` is an absolute shell offset and is not valid for these layouts; do not
use it or bypass the typed ioctl through raw BAR access. Provider metadata's
absolute control base must be translated before using this API.

Provider reads combine the static shell descriptor
with live availability, health, endpoint/binding generations, decouple/idle
state, firmware ABI IDs, and the complete 256-bit firmware image identity.

A generation change, decouple, abort, or provider reset discards private state,
flushes stale committed entries, terminates selected-application MMIO, and
requires a fresh firmware generation acknowledgement. Recovery invalidates the
published firmware identity; live R5 firmware must republish before another
bind. Tokens do not reset on normal rebinding.

Quiesce fences new application packets at packet boundaries while allowing
already committed responses to drain. Firmware acknowledgement is accepted
only when firmware work, both queues, staging, and selected-application MMIO
are idle.

Optional transfer features
--------------------------

``CYT_REG_PROVIDER_FEATURES`` (``0x0158``, read-only) reports optional transfer
features. Bit 31 marks the word as a feature word; an older provider returns
``DECERR`` and zero there, so firmware that reads zero uses the base protocol.

* Bit 0, stage defaults. ``CYT_REG_TX_DEFAULTS`` (``0x015c``) takes bit 8 to
  enable defaults and bits 5:0 for the stream identity. In a defaults stage an
  unwritten data lane is zero, an unwritten keep word is all ones, and an
  unwritten attribute takes the stage identity with ``last`` implied by the beat
  count. Commit validates explicit keep and attribute writes against these values.
  Commit and cancel end the stage defaults.
* Bit 1, receive occupancy. ``CYT_REG_RX_NONZERO_BEATS_LO`` (``0x0120``) and
  ``CYT_REG_RX_NONZERO_BEATS_HI`` (``0x0124``) give one bit per beat of the head
  packet, set when any data bit of that beat is nonzero. A beat whose bit is clear
  reads as zero, so firmware may zero-fill it instead of reading it.

* Bit 2, packet mover (``EN_V80_R5_PROVIDER_MOVER=1``, see below).
* Bit 4, host request window (``EN_V80_R5_PROVIDER_REQUEST_ROUTE=1``, see
  below). Set only when the shell routes the window.
* Bit 5, short pull (``EN_V80_R5_PROVIDER_MOVER_SHORT_PULL=1``, see below).

Base-protocol firmware does not read or write these registers and behaves as
before.

Packet mover
------------

The optional ``EN_V80_R5_PROVIDER_MOVER=1`` option (requires
``EN_V80_R5_PROVIDER=1``; the static build also requires ``EN_V80_R5_PLATFORM=1``)
lets the provider copy packets to and from R5 memory itself, so firmware moves no
packet word over the register window. The static block design enables CIPS
``S_AXI_LPD`` (128-bit, on the 250 MHz R5 LPD clock) behind a clock-converting
SmartConnect. Its only targets are the R5_0 TCM global window (``0xffe00000``,
256 KiB) and OCM (``0xfffc0000``, 256 KiB). The shell crosses the provider's
128-bit AXI4 master from ``aclk`` to ``xclk``. It cannot be combined with
``EN_AMC``, which uses the same port.

Registers ``0x01c0``-``0x01dc`` (``CYT_REG_MOVER_*``) hold the receive buffer,
capacity and descriptor addresses, the transmit source and completion addresses,
the receive arm, the transmit doorbell (bytes in bits 12:0, stream identity in
bits 21:16) and a status word. Addresses are bus addresses (TCM global or OCM)
aligned to 16 bytes.

* Receive: an arm allows one push. When the head packet is complete, the mover
  writes its bytes to the buffer, then the descriptor (bytes, beats, generation,
  one ``id | last << 6`` byte per beat), and, after all write responses, the
  nonzero packet token at descriptor offset 0. The packet is popped when that
  write completes. A packet larger than the capacity is described but neither
  copied nor popped.
* Transmit: the doorbell is checked like a commit. The mover waits for a free
  slot, reads the bytes, fills keep, identity and ``last`` from the length,
  zeroes the bytes past the end, commits, and writes
  ``0x80000000 | token[15:0] << 8 | result`` to the completion word.
* Short pull (``EN_V80_R5_PROVIDER_MOVER_SHORT_PULL=1``, feature bit 5): doorbell
  bits 31:24 give the number of 64-byte beats to read (0: all, more than the packet
  is ``BAD_LENGTH``). The mover reads only those beats and writes the remaining
  slot entries as zero beats, one per cycle, so the packet keeps its length. Without
  the option these bits must be zero.
* A pull rung before an arm finishes before the push starts, so one buffer can
  serve both directions. An epoch change cancels the arm; a running transfer
  drains without publishing. Register staging and ``RX_POP`` answer ``BUSY``
  while the mover owns the queue, and the quiesce acknowledgement waits for it.

The firmware library uses the mover when the feature is present and the
transport can translate buffer addresses (``bus_address``). Its send then
returns once the doorbell is posted and reports the pull's result with the next
send; the buffer must not change before ``cyt_provider_send_complete`` or the next
send or receive returns. ``cyt_provider_send_prefix`` sends a packet whose bytes past a given length are
zero: with the short pull it reads only the beats that hold data, otherwise it is
``cyt_provider_send``.

Host request window
-------------------

The optional ``EN_V80_R5_PROVIDER_REQUEST_ROUTE=1`` option (requires
``EN_V80_R5_PROVIDER=1`` on a V80 shell) routes a 512-bit AXI4 write leg of
region 0 into the provider's request window. The host writes a request as 64-byte
beats at a 4 KiB window (driver mapping ``MMAP_REQUEST_WINDOW``, write-combining)
and then rings a doorbell with the byte count and stream identity. The window
shares the request stream with the DMA path at packet granularity: a doorbell
waits while a DMA packet is open, and a window packet holds the stream. The
driver maps the window only when built with the same option. See the design note
``REQWIN.md`` for the address map, ordering, errors and the bridge side.

Build flow
----------

The static and shell builds must render the same provider boundary:

#. Build a custom static checkpoint with ``BUILD_STATIC=1``,
   ``EN_V80_R5_PLATFORM=1``, ``EN_V80_R5_PROVIDER=1``, and the same static
   boundary clock used by the later shell (``SCLK_F=333`` for the V80 PR
   flow).
#. Point a separate V80 ``BUILD_SHELL=1``, ``EN_PR=1`` invocation at that
   custom static checkpoint and set ``EN_V80_R5_PROVIDER=1``.
#. Build applications separately from the routed shell export. Applications
   request only ``N_COPROCESSOR_PORTS=1``.

Before synthesis, generate the static/shell/application projects and run the
``platform-design-check`` and ``provider-project-design-check`` targets. These
validate CIPS, address ranges, interface widths, clock associations and
frequencies, supported CDC IP, generated source inventory, and block-design
DRCs without implementing hardware.

The provider source includes device-free executable models, full-width
Verilator queue/AXI tests, strict render checks, and a freestanding polling
firmware library/fixture in the local coyote-cpu project. Vivado project
generation, synthesis, route, PDI composition, and physical execution are
intentionally left to final manual validation.

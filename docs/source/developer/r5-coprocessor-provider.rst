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

The firmware library copies packet data, keep and attribute words as blocks when
the transport supplies ``read_blocks``/``write_blocks``. The R5 transport selects
them with ``CYT_PROVIDER_R5_BLOCKS``: ``0`` one access per word (default), ``1``
LDM/STM bursts of eight words, ``2`` LPD DMA channels 0 to 3 between TCM (global
address ``0xffe00000`` plus the local address) or OCM and the provider window, ``3``
as ``1`` with the RX pages mapped Normal non-cacheable by the MPU. The
provider is a 32-bit AXI4-Lite slave, so the static interconnect splits every
burst into single-word accesses. A burst removes the per-word round trip between
the R5 and the PL, not the provider access itself.

The provider source includes device-free executable models, full-width
Verilator queue/AXI tests, strict render checks, and a freestanding polling
firmware library/fixture in the local coyote-cpu project. Vivado project
generation, synthesis, route, PDI composition, and physical execution are
intentionally left to final manual validation.

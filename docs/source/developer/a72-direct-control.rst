V80 A72 direct control window
=============================

With ``EN_APU=1`` the A72 reaches the shell control map (``axi_main``) through
CIPS ``M_AXI_FPD`` at ``0x4_0000_0000``, the same path the host's PCIe BAR4
takes: the static SmartConnect (64 to 512-bit), two 512-bit static register
slices, the shell control SmartConnect (static to shell clock, 512 to 64-bit,
AXI4 to AXI4-Lite), the dynamic register arrays and the dynamic crossbar. For a
32-bit register access that is about 355 ns of PL round trip (370 ns for a
write).

The optional ``EN_APU_DIRECT_CTRL=1`` adds a direct window for the vFPGA user
registers. It is disabled by default and changes nothing when off.

Address map (A72 physical)
--------------------------

* ``0x4_0000_0000`` - ``0x4_0FFF_FFFF``: the shell window, unchanged.
* ``0x4_1000_0000`` - ``0x4_1FFF_FFFF``: the direct window, with the shell
  window's layout:

  * ``+0x000``: identity, ``0x0000_0001_4150_5543`` (``"APUC"``, version 1),
    read-only; ``+0x008``: scratch. Both answer at the CIPS port.
  * ``+0x10_0000 + i * 0x4_0000 + 0x2_0000``: vFPGA ``i``'s 64-KiB user
    window. The vFPGA sees the offset inside the window on its ``axi_ctrl``
    port, as through the shell window.
  * Any other address answers DECERR. Shell configuration, vFPGA configuration
    and TLB registers are not reachable through the direct window.

Software should read the identity word before using the window: an access the
image does not answer raises an SError on the A72.

The A72 Linux maps the vFPGA user windows of both the shell and the direct
window through ``/dev/vfpga-user`` (the ``coyote,mmio-window`` driver), which
gives Device-nGnRE (posted writes) instead of ``/dev/mem``'s Device-nGnRnE.
The node declares the direct windows on every image, so the identity check
above still applies before mapping them.

Path
----

``apu_ctrl_port`` (static layer, ``xclk``) takes ``M_AXI_FPD``, registers its
request channels and splits the shell window (back into the static
SmartConnect) from the direct window (AXI4-Lite, one read and one write in
flight, bursts split into single beats). A direction changes window only when
its outstanding transactions in the other window have completed.
``axil_handshake_ccross`` crosses into the vFPGA control clock (``aclk``, or
``uclk`` with ``EN_UCLK``), ``apu_direct_route`` selects the vFPGA, and
``APU_DIRECT_CTRL_STAGES`` (default 1) register slices lead to ``axil_mux2``,
which shares the vFPGA's user control port with the shell path ahead of the
decoupler. Decoupling applies to both paths alike.

The direct round trip is about 55 ns (simulated, one-cycle vFPGA slave); the
identity register answers in 9 ns. The shell window costs one more ``xclk``
cycle per request than without the option.

Build
-----

The option changes the static layer (``M_AXI_FPD`` leaves the static block
design as ``axi_apu`` and the shell window returns as ``axi_apu_shell``) and
the shell, so both must be built with it; A72 statics are built together with
their shell. It is exported to application builds like ``EN_APU``.

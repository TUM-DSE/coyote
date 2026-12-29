# Versal multi-region full-shell flow

The immutable Versal `BUILD_SHELL` flow accepts one complete configuration
(`N_CONFIG=1`) with 1–15 application regions (`N_REGIONS`, default 1). A
three-region build uses the existing `load_apps(VFPGA_C0_0 ... VFPGA_C0_2 ...)`
registration. Each application is synthesized independently, then all region
checkpoints are linked and implemented together as one complete seed shell.
Counts accepted by the build flow are not evidence of legal floorplan capacity.
The non-Versal immutable flow remains single-region.

For region `r`, generated artifacts use these stable names:

- source key `VFPGA_C0_<r>`;
- synthesis checkpoint `checkpoints/config_0/user_synthed_c0_<r>.dcp`;
- reconfigurable cell `inst_shell/inst_dynamic/inst_user_wrapper_<r>`;
- seed partial/debug files `bitstreams/config_0/vfpga_c0_<r>.pdi/.ltx`.

The linked/routed combined checkpoints retain their existing names. Finalization
black-boxes every application leaf before routing-locking the resident shell;
the routed seed checkpoint still contains all region implementations. This is a
complete seed-image flow, not a separately selected-region replacement API.

CMake dependency inventories and the existing synthesis, timing-oracle,
physical-stage and bitgen loops enumerate the configured regions. The immutable
Versal link/finalize Tcl guards now admit the supported one-configuration,
1–15-region topology and explicitly retain the no-nested-reconfiguration
constraint. Non-Versal finalization still rejects multiple regions. Existing
floorplan, static-shell, provider and peer restrictions remain unchanged.

## Application builds that implement some regions

By default a Versal `BUILD_APP` build links every region's module against the
shell's locked checkpoint (`checkpoints/shell_routed_locked.dcp`, every region a
black box) and places and routes all of them again. Routing a region again can
fail even when its module is unchanged, because the new routes near the region
edge can collide with routing the locked static design took next to the
shell's own module.

`APP_REBUILD_REGIONS` (for example `2`, or `0,2`) implements only the listed
regions. The link starts from the shell's routed configuration 0
(`checkpoints/config_0/shell_routed_c0.dcp`, exported by the shell build):

1. the listed regions become black boxes (`update_design -black_box`);
2. `lock_design -level routing` locks the static design and every other
   region's module with its placement and routing;
3. the new modules fill the listed regions (`read_checkpoint -cell`);
4. opt, place and route then implement only the listed regions.

Bitgen writes partials (`bitstreams/config_0/vfpga_c0_<r>.pdi/.ltx`) only for
the listed regions; the shell's partials stay valid for the others.
`APP_WRITE_FULL_IMAGE=ON` also writes a full device image of the application
configuration under `bitstreams/config_0/full_image/` (assembled like the
shell's `cyt_top.pdi`, including any R5 or A72 firmware).

The retained regions are checked twice against the shell's routed
configuration 0, after linking (`reports/config_0/app_retained_regions_link_c0.json`)
and before bitgen writes any image (`reports/config_0/app_retained_regions_c0.json`).
Each check fingerprints every primitive cell of the region with its LOC and
BEL, and the `ROUTE` of every net inside the region and of every boundary net
no implemented region shares. Boundary nets shared with an implemented region
(clocks, for example) are counted, not compared; their static part is covered
by native PR verification. Any difference fails the build: this check is never
advisory, since the retained regions get no new image. The empty default keeps
the previous behaviour. Only one configuration is supported.

## Per-application debug routing

Each application debug hub retains its vendor 2 MiB aperture:

```
region r: 0x020240000000 + r * 0x200000
```

The static PMC NoC mapping reserves the next power-of-two aperture covering all
regions (e.g. 8 MiB for three regions), including static-only builds. The
resident dynamic-layer router decodes each complete aperture and connects it to
the corresponding application hub; the native hub address is preserved in
Vivado debug metadata and LTX files. Unused mapped apertures return DECERR.
The external checkpoint boundary is unchanged. The generated static checkpoint
must be rebuilt with the matching region count: the checked-in one-region
checkpoint does not provide the additional address range.

The router permits one outstanding read and one outstanding write
independently. In multi-region debug routing, each decoded request first enters
a central per-region elastic request relay before the existing endpoint buffer;
the relay uses the generic AXI buffer with response storage enabled as well.
Endpoint-local response ownership and endpoint reset copies remain unchanged,
and the one-region path remains a direct wire-through. This adds one elastic
request stage and one response stage to multi-region debug latency while removing endpoint READY
feedback from the deep address-demux path. Read ownership lasts through the
final response handshake; write ownership lasts from accepted AW through all
beats and the B response. W is backpressured until AW selects an owner. Unmapped reads return
`ARLEN+1` DECERR beats, and unmapped writes drain `AWLEN+1` beats before a
DECERR response. Reset drops outstanding ownership; accesses to application
regions should be quiesced during reconfiguration.

## Validation boundary

`tests/region_flow` drives the production link/finalize/bitgen Tcl against a
recording Vivado command boundary and checks the actual CMake artifact inventory
for one and three regions, invalid topology rejection, per-region linked cells,
all-region blackboxing order and seed partial outputs. `tests/debug_routing`
renders the production dynamic-top template and simulates its actual debug
boundary/router connectivity at one and three regions; its Tcl checks verify
per-region hub addresses and the static NoC aperture calculation.

These device-free checks do not elaborate the complete Coyote design, synthesize
application RTL, prove floorplan capacity, or validate native DFX/DRC/routing,
timing, LTX, bitstream or runtime behavior. Those remain full-shell build and
physical acceptance requirements. They also cover `APP_REBUILD_REGIONS`: the
link calls, black-boxing order, partials, the full image, and the CMake
inventory and option validation. Whether a retained region is unchanged is
established only by the fingerprints of a real build.

#!/usr/bin/env bash
# Rebuild the PLM that write_device_image generated so that it does not print its
# boot log to the PS UART.
#
# Usage: plm_no_uart_print.sh <retained versal_plm app dir> <plm.elf to replace>
#
# The app directory is the one Vivado keeps with `set_param hsi.retainPlmAppDir 1`
# (<pdi dir>/retains/versal_plm). If the PLM has no UART console (no
# STDOUT_BASEADDRESS), the PLM is left unchanged. Otherwise the BSP is rebuilt with
# PLM_PRINT_NO_UART, which is what the xilplmi option plm_uart_dbg_en=false sets:
# the UART is still initialised for later software and the log still goes to the
# PLM's memory buffer, but nothing is written to the UART.
#
# On the V80, a PLM that prints to UART0 leaves CPM5 PCIe link training stuck after
# a PDI load (Gen1, data link layer down); the same PLM without the prints links at
# Gen4. Coyote's rebuilt V80 static enables the PS UARTs, the shipped one does not.
set -euo pipefail

app=$1
plm=$2
bsp=$app/versal_plm_bsp
xparams=$(echo "$bsp"/*/include/xparameters.h)

if [ ! -f "$xparams" ]; then
    echo "plm_no_uart_print: no retained PLM BSP under $app" >&2
    exit 1
fi
if ! grep -q '^#define STDOUT_BASEADDRESS' "$xparams"; then
    echo "plm_no_uart_print: PLM has no UART console; keeping $plm"
    exit 0
fi
if ! grep -q '^#define PLM_PRINT_NO_UART' "$xparams"; then
    printf '\n/* Coyote: no PLM boot log on the UART */\n#define PLM_PRINT_NO_UART\n' >> "$xparams"
fi

export PATH="${XILINX_VIVADO:?XILINX_VIVADO is not set}/gnu/microblaze/lin/bin:$PATH"
make -C "$bsp" clean > "$app/coyote_rebuild.log" 2>&1
make -C "$bsp" all >> "$app/coyote_rebuild.log" 2>&1
rm -f "$app/executable.elf"
make -C "$app" >> "$app/coyote_rebuild.log" 2>&1
cp -f "$app/executable.elf" "$plm"
echo "plm_no_uart_print: rebuilt $plm without UART prints"

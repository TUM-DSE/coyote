"""Check which host-stream modules the application wrapper instantiates."""
import collections
from pathlib import Path
import jinja2

root = Path(__file__).resolve().parents[2]
template = jinja2.Environment(trim_blocks=True, lstrip_blocks=True).from_string(
    (root / 'hw/templates/common/user_wrapper_tmplt.txt').read_text())
for en_mem in (0, 1):
    for forward in (None, 0, 1):
        cfg = collections.defaultdict(int, fpga_arch='versal', flow='user',
                                      en_strm=1, en_mem=en_mem)
        if forward is not None:
            cfg['en_user_host_forward'] = forward
        text = template.render(cnfg=cfg, c_reg=0)
        credits = sum(text.count(f'local_credits_host_{d} #(') for d in ('rd', 'wr'))
        forwards = sum(text.count(f'local_forward_host_{d} #(') for d in ('rd', 'wr'))
        expected = (0, 2) if forward else (2, 0)
        if (credits, forwards) != expected:
            raise SystemExit(f'en_mem={en_mem} forward={forward}: '
                             f'credits={credits} forward={forwards}, expected {expected}')
print('user wrapper host-stream module selection: PASS')

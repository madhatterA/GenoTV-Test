"""Guards shared by the libmpv Metal build scripts so libplacebo can never again be built without glslang."""
from pathlib import Path
import shutil
import subprocess
import sys

HEADER = 'glslang/build_info.h'


def ensure_build_info(molten):
    """glslang's generated build_info.h must exist before libplacebo is configured; generate it if missing."""
    glslang = Path(molten) / 'External/glslang'
    header = glslang / 'build/include' / HEADER
    if not header.exists():
        header.parent.mkdir(parents=True, exist_ok=True)
        subprocess.run([sys.executable or 'python3', 'build_info.py', str(glslang), '-i', 'build_info.h.tmpl',
                        '-o', str(header)], cwd=glslang, check=True)
    assert header.exists(), header


def fresh_build_dir(build):
    """meson reuses cached configure checks, so a stale dir would keep an old 'header: NO' result."""
    if Path(build).exists():
        shutil.rmtree(build)


def assert_glslang_configured(build):
    log = (Path(build) / 'meson-logs/meson-log.txt').read_text(errors='replace')
    assert f'Has header "{HEADER}" : YES' in log, f'libplacebo configured without glslang ({build})'


def assert_exports_glslang(binary):
    symbols = subprocess.check_output(['nm', str(binary)], text=True)
    assert '_pl_glslang_init' in symbols, f'{binary} has no _pl_glslang_init (libplacebo built without glslang)'

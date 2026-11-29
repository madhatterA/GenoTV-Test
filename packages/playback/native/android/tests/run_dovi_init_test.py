"""Compile the real pinned/patched FFmpeg init function against codec mocks."""
import os
from pathlib import Path
import subprocess
import sys
import tempfile

source = Path(sys.argv[1]).read_text()
start = source.index('static av_cold int mediacodec_decode_init(')
end = source.index('\n}\n', start) + 3
body = source[start:end]
root = Path(__file__).resolve().parent
work = Path(tempfile.mkdtemp(prefix='vp-dovi-native-test-'))
(work / 'dovi_init_body.inc').write_text(body)
command = [os.environ.get('CC', 'cc'), '-std=c11', '-Wall', '-Wextra', '-Werror',
           '-fsanitize=address,undefined',
           '-I', str(work), str(root / 'dovi_init_test.c'), '-o', str(work / 'test')]
print('compile:', ' '.join(command), flush=True)
subprocess.run(command, check=True)
subprocess.run([str(work / 'test')], check=True)
print('exit=0; native harness artifacts retained at', work)

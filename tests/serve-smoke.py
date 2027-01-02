"""Offline pipe tests. Run separately from make check, e.g.:

    python3 tests/serve-smoke.py
    python3 tests/serve-smoke.py /path/to/guile
    python3 tests/serve-smoke.py --package /path/to/schemer

The source case needs the project's Guile library paths. The package
wrapper supplies its own. Neither case needs a model or credentials.
"""

import argparse
import os
from pathlib import Path
import select
import shutil
import signal
import subprocess
import tempfile
import time

AGENT = Path(__file__).resolve().parents[1] / 'bin/agent'
TIMEOUT = 8


def expect_reply(pipe, expected):
    # No ready banner: require a complete flushed reply before sending EOF.
    # A partial line must not turn a timed poll into a blocking readline.
    deadline = time.monotonic() + TIMEOUT
    data = b''
    while data != expected:
        left = deadline - time.monotonic()
        if left <= 0 or not select.select([pipe], [], [], left)[0]:
            raise TimeoutError(f'waiting for notebook reply; got {data!r}')
        chunk = os.read(pipe.fileno(), 4096)
        data += chunk
        if not chunk or not expected.startswith(data):
            raise RuntimeError(f'expected {expected!r}, got {data!r}')


def smoke(command, libraries, request):
    with tempfile.TemporaryDirectory(prefix='serve-', dir='/tmp') as tmp:
        home = Path(tmp).resolve()
        chats = home / 'chats'
        env = dict(libraries, HOME=str(home), AGENT_CHATS=str(chats),
                   TMPDIR=str(home), PATH=os.defpath, GUILE_AUTO_COMPILE='0')
        with subprocess.Popen(command + ['--serve'], env=env, cwd=home,
                              stdin=subprocess.PIPE, stdout=subprocess.PIPE,
                              start_new_session=True) as child:
            try:
                if request:
                    child.stdin.write(b'(notebook)\n')
                    child.stdin.flush()
                    expect_reply(child.stdout, f'(notebook "{chats}")\n'.encode())
                    if not chats.is_dir():
                        raise RuntimeError('missing notebook directory')
                    (chats / "current.scm").write_text('(user (text . "saved"))\n')
                    child.stdin.write(b'(history (generation . 3) (editor))\n')
                    child.stdin.flush()
                    expect_reply(child.stdout,
                                 f'(history 3 "{chats}" "main" ((user "saved")) ())\n'.encode())
                try:
                    # communicate closes stdin, drains stdout and waits for exit.
                    output, _ = child.communicate(timeout=TIMEOUT)
                except subprocess.TimeoutExpired:
                    raise TimeoutError('waiting for clean exit after EOF') from None
                if child.returncode or output:
                    raise RuntimeError(f'exit {child.returncode}, unexpected stdout {output[:200]!r}')
            except BaseException:
                # Include any helpers in the kill, then reap our direct child.
                try:
                    os.killpg(child.pid, signal.SIGKILL)
                except ProcessLookupError:
                    pass
                child.wait()
                raise


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    target = parser.add_mutually_exclusive_group()
    target.add_argument('guile', nargs='?', default='guile')
    target.add_argument('--package')
    parser.add_argument('--agent', type=Path, help='run an alternate bin/agent with Guile')
    args = parser.parse_args()
    libraries = {}
    if args.package:
        if args.agent:
            parser.error('--agent and --package are alternatives')
        command = [os.path.abspath(args.package)]
    else:
        guile = shutil.which(args.guile)
        if not guile:
            parser.error(f'cannot find {args.guile}')
        command = [os.path.abspath(guile), '--no-auto-compile', '-e', 'main', '-s',
                   str((args.agent or AGENT).resolve())]
        for name in ('GUILE_LOAD_PATH', 'GUILE_LOAD_COMPILED_PATH'):
            if name in os.environ:
                libraries[name] = os.environ[name]
    print(' '.join(command), flush=True)
    failures = 0
    for request, name in [(False, 'startup + immediate EOF'), (True, 'main history + EOF')]:
        try:
            smoke(command, libraries, request)
        except (OSError, RuntimeError) as error:
            print(f'FAIL {name}: {error}', flush=True)
            failures += 1
        else:
            print(f'PASS {name}', flush=True)
    return bool(failures)


if __name__ == '__main__':
    raise SystemExit(main())

"""Named session over Hubert's stdio protocol. No network or desktop."""
from pathlib import Path
import os
import select
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
MODEL = r'''
(use-modules (agent serve) (agent model))
(define model
  ((@@ (agent model) %make-model) "offline" "test/offline"
   (lambda (request stream)
     (let* ((messages (caddr request)) (last (car (reverse messages)))
            (question (assq-ref (cdr last) 'text)))
       (cond
         ((equal? question "fail")
          '(assistant (text . "")
             (calls ((id . "f1") (name . "missing") (args . "{}"))
                    ((id . "f2") (name . "missing") (args . "{}"))
                    ((id . "f3") (name . "missing") (args . "{}")))))
         ((equal? question "read")
          '(assistant (text . "") (calls ((id . "read1") (name . "read-file")
                                          (args . "{\"path\":\"log\"}")))))
         (else
           (when (equal? question "continue")
             (unless (and (string-contains (car request) "fresh brief")
                          (not (string-contains (car request) "obsolete brief")))
               (error "stale brief after restart")))
           (let ((text (format #f "seen ~a ~a" (length messages)
                               (or question (assq-ref (cdr last) 'output)))))
             (stream text)
             `(assistant (text . ,text)))))))))
(set! (@@ (agent serve) model-named) (lambda (_) model))
(serve #:session "work")
'''
ASK = '(ask (text . "{}") (editor) (tools ("read-file" "read" ("path"))))'


def run(home, restart=False):
    env = {k: os.environ[k] for k in ("GUILE_LOAD_PATH", "GUILE_LOAD_COMPILED_PATH", "PATH")
           if k in os.environ}
    env.update(HOME=home, AGENT_CHATS=home, AGENT_EFFORT="low")
    p = subprocess.Popen(["guile", "--no-auto-compile", "-L", str(ROOT), "-c", MODEL],
                         cwd=home, env=env, stdin=-1, stdout=-1, bufsize=0)

    def send(msg):
        p.stdin.write((msg + "\n").encode())

    def wait(tag):
        end = time.monotonic() + 8
        data = bytearray()
        while select.select([p.stdout], [], [], max(0, end-time.monotonic()))[0]:
            b = p.stdout.read(1)
            assert b, (tag, data)
            data.extend(b)
            if b == b"\n":
                line = data.decode()
                assert not line.startswith("(error"), line
                if line.startswith("(" + tag):
                    return line
                data.clear()
        raise TimeoutError(tag)

    try:
        if restart:
            send(ASK.format("continue"))
            assert 'seen 9 continue' in wait('text')
            wait("done")
            send(ASK.format("fail"))
            assert 'missing failed 3 times' in wait("done")
            send(ASK.format("after limit"))
            assert "after limit" in wait("text")
            wait("done")
        else:
            send('(status (editor))')
            assert '(effort . "low")' in wait('status')
            for choice, expected in [('high', 'high'), ('default', 'default'), ('inherit', 'low')]:
                send(f'(effort "{choice}" (editor))')
                assert f'(effort . "{expected}")' in wait('status')
            send('(model "ollama/qwen3" (editor))')
            assert '(effort . #f)' in wait('status')
            send('(model "chatgpt/gpt-5.2" (editor))')
            assert '(effort . "low")' in wait('status')
            send(ASK.format("read"))
            assert 'disk-page' in wait("call")
            send(ASK.format("redirect"))
            wait("queued")
            send('(result 1 ok "hello")')
            assert 'seen 4 redirect' in wait("text")
            wait("done")
            send(ASK.format("read"))
            wait("call")
            send("(stop)")
            wait("stopped")
            send('(result 2 ok "late")')
        p.stdin.close()
        assert p.wait(5) == 0
    finally:
        if p.poll() is None:
            p.kill()
            p.wait()


with tempfile.TemporaryDirectory() as home:
    brief = Path(home) / "brief.org"
    brief.write_text("obsolete brief")
    run(home)
    brief.write_text("fresh brief")
    run(home, restart=True)
    assert "obsolete brief" in (Path(home) / "session-work.scm").read_text().splitlines()[0]
    assert not (Path(home) / "current.scm").exists()
    assert "late" not in (Path(home) / "session-work.scm").read_text()
    # No host Git configuration or identity. The session still gets a backup.
    backup = subprocess.check_output(["git", "-C", home, "show", "HEAD:session-work.scm"])
    assert backup == (Path(home) / "session-work.scm").read_bytes()
    print("PASS Schemer read, steering, stop, late reply, restart and local backup")

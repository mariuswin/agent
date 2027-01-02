"""Offline cross-process tests for the Schemer job service and Hubert history."""
from pathlib import Path
import fcntl
import os
import select
import subprocess
import tempfile
import time

ROOT = Path(__file__).resolve().parents[1]
CLI = ["guile", "--no-auto-compile", "-e", "main", "-s", str(ROOT / "bin/agent")]


def until(condition):
    deadline = time.monotonic() + 10
    while not condition():
        if time.monotonic() > deadline:
            raise TimeoutError(condition)
        time.sleep(.05)


def history(p):
    p.stdin.write(b"(history (generation . 1) (editor))\n")
    return receive(p, "(history ")


def receive(p, prefix):
    assert select.select([p.stdout], [], [], 10)[0], prefix
    line = p.stdout.readline().decode()
    assert line.startswith(prefix), line
    return line


def test(home):
    env = {k: os.environ[k] for k in ("GUILE_LOAD_PATH", "GUILE_LOAD_COMPILED_PATH", "PATH")
           if k in os.environ}
    env.update(HOME=str(home), AGENT_CHATS=str(home))
    queue = home / ".schemer-queue"
    clients = []

    def client(name):
        p = subprocess.Popen(CLI + ["--serve", name], env=env, cwd=home,
                             stdin=-1, stdout=-1, bufsize=0)
        clients.append(p)
        return p

    def state(job, status, code=None):
        d = home / "jobs" / job
        d.mkdir(exist_ok=True, parents=True)
        text = f"#+TITLE: {job} fixture\n#+STATE: {status}\n#+CHECK: test\n"
        if code is not None:
            text += f"#+CHECK_EXIT: {code}\n#+CHECKED: {'passed' if not code else 'failed'}\n"
        (d / "tmp").write_text(text)
        (d / "tmp").replace(d / "job.org")

    def record(name, job):
        state(job, 'running')
        subprocess.run(["guile", "--no-auto-compile", "-L", str(ROOT), "-c",
                        '(use-modules (agent job-service)) '
                        f'(register-session-job! "{name}" (string-append (getcwd) "/jobs/{job}"))'],
                       cwd=home, env=env, check=True, timeout=10)

    def running():
        with (queue / "service.lock").open("a") as f:
            try:
                fcntl.flock(f, fcntl.LOCK_EX | fcntl.LOCK_NB)
                return False
            except BlockingIOError:
                return True

    def stop():
        subprocess.run(CLI + ["--stop-job-service"], env=env, cwd=home, check=True, timeout=10)
        until(lambda: not running())

    a_file = home / "session-a.scm"
    a_file.write_text('(user (text . "task") (context . "private context"))\n'
                      '(assistant (text . "answer"))\n'
                      '(tool (output . "raw output"))\n'
                      '(compaction (first . 1) (text . "internal summary"))\n')
    record("a", "alpha")
    record("b", "beta")
    try:
        a, b = client("a"), client("b")
        first = history(a)
        assert all(w in first for w in ("task", "answer", "alpha"))
        assert all(w not in first for w in ("private context", "raw output", "internal summary", "beta"))
        second = history(b)
        assert "beta" in second and "alpha" not in second and "task" not in second
        assert running()
        # A long interactive turn owns A's lock. B must finish independently.
        with a_file.open("a") as f:
            fcntl.flock(f, fcntl.LOCK_EX)
            state("alpha", "done", 0)
            state("beta", "failed", 1)
            line = receive(b, "(job-update 1 \"beta\" finished")
            assert "exit status 1" in line and "alpha" not in line and "/beta/log" in line
            assert "job-id" not in a_file.read_text()
        assert "exit status 0" in receive(a, '(job-update 1 "alpha" finished')
        record("a", "later")
        assert "later" in receive(a, '(job-update 1 "later" running')
        for p in (a, b):
            p.stdin.close()
            assert p.wait(5) == 0
        # The daemon outlives both editors.
        state("later", "done", 124)
        until(lambda: "timeout" in a_file.read_text())
        stop()
        # Replay an already delivered record as if killed just after append.
        record("a", "alpha")
        state("alpha", "done", 0)
        record("b", "cancel")
        (home / "jobs/cancel/stop").touch()
        state("cancel", "stopped")
        b = client("b")
        until(lambda: not list(queue.glob("job-*")))
        assert "cancelled" in history(b)
        assert a_file.read_text().count('(job-id . "alpha")') == 1
        replay = history(client("a"))
        assert "alpha" in replay and "timeout" in replay and "beta" not in replay
        assert not (home / "current.scm").exists()
        print("PASS owner routing, offline delivery, lock retry, timeout, cancellation, restart, dedup and history")
        # Exercise the actual job request and repository copy. Only replace
        # the worker's model/sandbox portion with a deterministic child.
        project = home / "repo"
        project.mkdir()
        (project / "file").write_text("original")
        for args in (["init", "-q"], ["add", "file"],
                     ["-c", "user.name=Test", "-c", "user.email=test@example.org",
                      "commit", "-qm", "base"]):
            subprocess.run(["git", *args], cwd=project, env=env, check=True, timeout=10)
        worker = home / "fixture.scm"
        worker.write_text(r'''
(use-modules (agent jobs) (agent notebook) (agent serve) (agent job-service))
(define (main args)
  (cond ((member "--job" args)
         (setsid)
         (let ((dir (caddr args)))
           (sleep 2)
           (unless (equal? (job-ref* dir "SESSION") "work") (error "owner"))
           (unless (equal? "original" (read-text (string-append (job-ref* dir "WORK") "/file")))
             (error "missing copy"))
           ((@@ (agent jobs) set-job-keyword!) dir "STATE" "done")))
        ((member "--job-service" args) (setsid) (job-service!))
        (else (agent-script (car args)) (serve #:session "work"))))
''')
        p = subprocess.Popen(["guile", "--no-auto-compile", "-L", str(ROOT), "-e", "main",
                              "-s", str(worker)], cwd=project,
                             env={**env, "GUILE_LOAD_PATH": str(ROOT) + ":" + env.get("GUILE_LOAD_PATH", ""),
                                  "AGENT_CHATS": str(home / "chats")},
                             stdin=-1, stdout=-1, bufsize=0)
        clients.append(p)
        try:
            history(p)
            p.stdin.write(b'(job (task . "launch test") (editor))\n')
            receive(p, '(job-update 1 #f preparing')
            line = receive(p, '(')
            if ' running ' in line:
                line = receive(p, '(')
            assert 'Job started' in line, line
            p.stdin.close()
            assert p.wait(5) == 0
            transcript = home / "chats/repo/session-work.scm"
            until(lambda: transcript.exists() and "launch test — done" in transcript.read_text())
            print("PASS project copy, job startup and detached worker completion")
        finally:
            subprocess.run(CLI + ["--stop-job-service"], env={**env, "AGENT_CHATS": str(home / "chats")},
                           cwd=home, timeout=10, check=True)
            until(lambda: not (home / "chats/.schemer-queue/stop").exists())
    finally:
        for p in clients:
            if p.poll() is None:
                p.kill()
                p.wait()
        if running():
            stop()


with tempfile.TemporaryDirectory() as d:
    test(Path(d))

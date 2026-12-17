import contextlib
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest

HOOK = os.path.join(os.path.dirname(os.path.dirname(os.path.dirname(
    os.path.abspath(__file__)))), "hooks", "no-ai-attribution.sh")

BLOCK = 2
DID_NOT_RUN = "the AI-attribution check did not run"

# The two markers the Claude Code harness actually appends, byte for byte.
TRAILER = "Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>"
GENERATED = "🤖 Generated with [Claude Code](https://claude.com/claude-code)"


def heredoc_commit(body):
    """The shape Claude Code uses for a multi-line message."""
    return "git commit -m \"$(cat <<'EOF'\nhooks: add tests\n\n" + body + "\nEOF\n)\""


def heredoc_pr(body):
    """The shape Claude Code uses for a pull request body."""
    return ("gh pr create --title \"hooks: fix\" --body \"$(cat <<'EOF'\n"
            "## Summary\n\n" + body + "\nEOF\n)\"")


def run_hook(command, path=None, cwd=None, timeout=None):
    payload = {"tool_name": "Bash", "tool_input": {"command": command}}
    if cwd is not None:
        payload["cwd"] = cwd
    env = dict(os.environ) if path is None else {"PATH": path}
    return subprocess.run([shutil.which("bash"), HOOK], input=json.dumps(payload).encode("utf-8"),
                          env=env, stdout=subprocess.PIPE, stderr=subprocess.PIPE, timeout=timeout)


def bin_dir(tools):
    """A directory to use as the whole PATH, holding only `tools` (name -> binary)."""
    path = tempfile.mkdtemp()
    for name, target in tools.items():
        os.symlink(target, os.path.join(path, name))
    return path


@contextlib.contextmanager
def message_file(body):
    """A commit message already on disk, as an earlier tool call would have left it."""
    directory = tempfile.mkdtemp()
    path = os.path.join(directory, "msg.txt")
    with open(path, "w", encoding="utf-8") as handle:
        handle.write("hooks: add tests\n\n" + body + "\n")
    try:
        yield path
    finally:
        shutil.rmtree(directory, ignore_errors=True)


@contextlib.contextmanager
def unused_path():
    """A path nothing has written yet, so only the command under test can be its source."""
    directory = tempfile.mkdtemp()
    try:
        yield os.path.join(directory, "msg.txt")
    finally:
        shutil.rmtree(directory, ignore_errors=True)


class AttributionCases:
    """A PreToolUse net under the Bash tool: a commit whose message carries AI
    attribution exits 2, which blocks the call and hands stderr to Claude.
    Anything else exits 0, including a command that only quotes a commit."""

    path = None  # None: the caller's PATH

    def assertBlocked(self, command, cwd=None):
        proc = run_hook(command, path=self.path, cwd=cwd)
        self.assertEqual(BLOCK, proc.returncode, command)
        self.assertIn("AI attribution", proc.stderr.decode("utf-8"))

    def assertPasses(self, command, cwd=None):
        proc = run_hook(command, path=self.path, cwd=cwd)
        self.assertEqual(0, proc.returncode, command)
        self.assertEqual(b"", proc.stderr)

    # -- where the message comes from

    def test_an_inline_trailer_is_blocked(self):
        self.assertBlocked('git commit -m "hooks: add tests\n\n' + TRAILER + '"')

    def test_a_trailer_in_a_heredoc_is_blocked(self):
        self.assertBlocked(heredoc_commit(TRAILER))

    def test_a_trailer_in_a_combined_short_option_is_blocked(self):
        self.assertBlocked('git commit -am "hooks: add tests\n\n' + TRAILER + '"')

    def test_a_trailer_after_an_escaped_newline_is_blocked(self):
        self.assertBlocked("git commit -m $'hooks: add tests\\n\\n" + TRAILER + "'")

    def test_a_trailer_option_is_blocked(self):
        self.assertBlocked('git commit -m "hooks: add tests" --trailer "' + TRAILER + '"')

    def test_a_message_piped_to_dash_f_is_blocked(self):
        self.assertBlocked("git commit -F - <<'EOF'\nhooks: add tests\n\n" + TRAILER + "\nEOF")

    def test_a_tab_stripped_heredoc_ends_at_its_indented_delimiter(self):
        # If the indented EOF did not end the body, the commit would be read as body text.
        self.assertBlocked("cat <<-EOF\n\tnotes\n\tEOF\n"
                           "git commit -m 'hooks: add tests\n\n" + TRAILER + "'")

    def test_a_message_piped_from_another_command_is_blocked(self):
        self.assertBlocked("printf '%s\\n' 'hooks: add tests' '' '" + TRAILER + "' | git commit -F -")

    def test_a_here_string_into_dash_f_is_blocked(self):
        self.assertBlocked('git commit -F - <<< "hooks: add tests\n\n' + TRAILER + '"')

    def test_a_message_file_redirected_into_dash_f_is_blocked(self):
        with message_file(TRAILER) as path:
            self.assertBlocked("git commit -F - < " + path)

    def test_a_message_file_written_in_the_same_command_is_blocked(self):
        with unused_path() as path:
            self.assertBlocked("cat > " + path + " <<'EOF'\nhooks: add tests\n\n" + GENERATED
                               + "\nEOF\ngit commit -F " + path)

    def test_a_message_file_printed_in_the_same_command_is_blocked(self):
        with unused_path() as path:
            self.assertBlocked("printf '%s\\n' 'hooks: add tests' '' '" + TRAILER + "' > " + path
                               + " && git commit -F " + path)

    def test_a_message_file_left_by_an_earlier_call_is_blocked(self):
        with message_file(TRAILER) as path:
            self.assertBlocked("git commit -F " + path)
            self.assertBlocked("git commit --file=" + path)

    def test_a_relative_message_file_is_read_from_the_call_cwd(self):
        with message_file(TRAILER) as path:
            self.assertBlocked("git commit -F msg.txt", cwd=os.path.dirname(path))

    def test_a_commit_after_git_config_options_is_blocked(self):
        self.assertBlocked('git -c core.hooksPath=/dev/null commit -m "hooks: add tests\n\n' + TRAILER + '"')

    def test_a_relative_message_file_is_read_from_the_git_dash_c_directory(self):
        with message_file(TRAILER) as path:
            self.assertBlocked("git -C " + os.path.dirname(path) + " commit -F msg.txt", cwd="/")

    def test_a_commit_behind_an_assignment_and_a_wrapper_is_blocked(self):
        self.assertBlocked("GIT_AUTHOR_DATE=now command git commit -m 'hooks: add tests\n\n" + TRAILER + "'")

    def test_a_commit_after_a_line_continuation_is_blocked(self):
        self.assertBlocked("git add -A && \\\n  git commit -m 'hooks: add tests\n\n" + TRAILER + "'")

    def test_a_commit_after_a_comment_with_an_apostrophe_is_blocked(self):
        self.assertBlocked("# don't push yet\ngit commit -m \"hooks: add tests\n\n" + TRAILER + "\"")

    # -- which markers count

    def test_the_claude_address_is_blocked_like_the_noreply_one(self):
        self.assertBlocked(heredoc_commit("Co-Authored-By: Claude <claude@anthropic.com>"))

    def test_a_claude_trailer_without_an_address_is_blocked(self):
        self.assertBlocked(heredoc_commit("Co-Authored-By: Claude"))

    def test_the_generated_with_marker_is_blocked(self):
        self.assertBlocked(heredoc_commit(GENERATED))

    def test_plain_generated_with_claude_code_is_blocked(self):
        self.assertBlocked(heredoc_commit("Generated with Claude Code"))

    # -- what passes

    def test_a_plain_commit_passes(self):
        self.assertPasses(heredoc_commit("The body says why."))

    def test_a_human_co_author_passes(self):
        self.assertPasses(heredoc_commit("Co-Authored-By: Ana Souza <ana@example.com>"))

    def test_a_human_named_claude_with_an_address_passes(self):
        self.assertPasses(heredoc_commit("Co-Authored-By: Claude Monet <claude@monet.example>"))

    def test_a_body_that_mentions_the_markers_mid_line_passes(self):
        self.assertPasses(heredoc_commit(
            "The net now blocks a plain Generated with Claude Code line,\n"
            "a trailer like Co-Authored-By: Claude <noreply@anthropic.com>,\n"
            "and one like Co-Authored-By: Claude with no address at all."))

    def test_a_clean_message_file_passes(self):
        with message_file("Co-Authored-By: Ana Souza <ana@example.com>") as path:
            self.assertPasses("git commit -F " + path)

    def test_a_fifo_named_as_the_message_file_does_not_hang_the_hook(self):
        directory = tempfile.mkdtemp()
        fifo = os.path.join(directory, "msg")
        os.mkfifo(fifo)
        try:
            proc = run_hook("git commit -F " + fifo, path=self.path, timeout=5)
            self.assertEqual(0, proc.returncode)
        finally:
            with contextlib.suppress(OSError):  # frees a reader left blocked on the fifo, if any
                os.close(os.open(fifo, os.O_WRONLY | os.O_NONBLOCK))
            shutil.rmtree(directory, ignore_errors=True)

    def test_a_command_that_is_not_a_commit_passes_even_when_it_quotes_the_trailer(self):
        self.assertPasses('git log --grep "' + TRAILER + '"')
        self.assertPasses('gh pr create --body "' + GENERATED + '"')

    def test_a_pr_body_that_quotes_a_commit_and_the_marker_passes(self):
        self.assertPasses(heredoc_pr("Reproduce with `git commit -F msg`.\n\n" + GENERATED))

    def test_a_python_heredoc_that_quotes_a_commit_and_the_trailer_passes(self):
        self.assertPasses("python3 - <<'EOF'\nmessage = '''hooks: add tests\n\n" + TRAILER
                          + "\n'''\nprint('git commit -m', message)\nEOF")

    def test_a_script_written_by_a_heredoc_that_holds_a_commit_passes(self):
        with unused_path() as path:
            self.assertPasses("cat > " + path + " <<'EOF'\ngit commit -m 'release\n\n" + TRAILER
                              + "'\nEOF")

    def test_a_clean_commit_chained_to_a_pr_that_carries_the_marker_passes(self):
        self.assertPasses('git commit -m "hooks: fix the net" && ' + heredoc_pr(GENERATED))

    def test_an_apostrophe_in_a_heredoc_message_does_not_swallow_the_next_command(self):
        self.assertPasses(heredoc_commit("Don't read past this body.") + " && " + heredoc_pr(GENERATED))


@unittest.skipUnless(shutil.which("bash") and shutil.which("jq"), "needs bash and jq")
class NoAiAttributionWithJqTest(AttributionCases, unittest.TestCase):
    """The cases on the caller's PATH, where the hook reads the call with jq."""


@unittest.skipUnless(shutil.which("bash") and shutil.which("cat") and shutil.which("awk"),
                     "needs bash, cat and awk")
class NoAiAttributionWithPython3Test(AttributionCases, unittest.TestCase):
    """The same cases on a PATH with no jq, where the hook reads the call with python3."""

    @classmethod
    def setUpClass(cls):
        cls.path = bin_dir({"cat": shutil.which("cat"), "awk": shutil.which("awk"),
                            "python3": sys.executable})

    @classmethod
    def tearDownClass(cls):
        shutil.rmtree(cls.path, ignore_errors=True)

    def test_this_path_has_no_jq(self):
        self.assertIsNone(shutil.which("jq", path=self.path))


@unittest.skipUnless(shutil.which("bash") and shutil.which("cat"), "needs bash and cat")
class NoAiAttributionWithoutAParserTest(unittest.TestCase):
    """When the hook cannot read the call, a call that mentions a commit is blocked with the
    reason, because a gate that did not run must not pass. Anything else goes through."""

    def run_with(self, tools, command):
        path = bin_dir({name: shutil.which(name) for name in tools})
        try:
            return run_hook(command, path=path)
        finally:
            shutil.rmtree(path, ignore_errors=True)

    def assertDidNotRun(self, proc):
        self.assertEqual(BLOCK, proc.returncode)
        self.assertIn(DID_NOT_RUN, proc.stderr.decode("utf-8"))

    def test_without_jq_or_python3_a_clean_commit_is_blocked_and_says_why(self):
        self.assertDidNotRun(self.run_with(["cat"], heredoc_commit("The body says why.")))

    def test_without_jq_or_python3_a_call_that_is_not_a_commit_passes(self):
        proc = self.run_with(["cat"], "ls -la")
        self.assertEqual(0, proc.returncode)
        self.assertEqual(b"", proc.stderr)

    @unittest.skipUnless(shutil.which("jq"), "needs jq")
    def test_without_awk_a_clean_commit_is_blocked_and_says_why(self):
        self.assertDidNotRun(self.run_with(["cat", "jq"], heredoc_commit("The body says why.")))


if __name__ == "__main__":
    unittest.main()

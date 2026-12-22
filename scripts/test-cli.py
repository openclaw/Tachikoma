"""Exercise the built CLIs with disposable profiles and synthetic input."""

import os
from pathlib import Path
import subprocess
import sys
import tempfile


def main(products, home):
    def run(binary, args, success=True):
        command = [products / binary, *args]
        if sys.platform == "darwin":
            command = ["/usr/bin/sandbox-exec", "-p", "(version 1)(allow default)(deny network*)", *command]
        result = subprocess.run(
            command,
            env={"HOME": home, "CFFIXED_USER_HOME": home, "PATH": os.defpath},
            stdin=subprocess.DEVNULL, capture_output=True, text=True, timeout=10,
        )
        if result.returncode < 0 or (result.returncode == 0) != success:
            raise AssertionError((binary, args, result.returncode))
        if success and result.stderr:
            raise AssertionError((binary, args, "unexpected stderr"))
        return result.stdout + result.stderr

    version = Path("VERSION").read_text().strip()
    for binary in ["tachikoma", "gpt5cli", "ai-cli"]:
        assert version in run(binary, ["--version"])
        help_text = run(binary, ["--help"])
        assert "usage" in help_text.lower() or "commands:" in help_text.lower()
        assert run(binary, ["-h"]) == help_text
        if binary == "tachikoma":
            for prefix in [[], ["config"]]:
                for command in [[], ["status"], ["show"], ["init"], ["add"], ["login"]]:
                    assert run(binary, prefix + command + ["--help"]) == help_text
                for cmd in ["status", "show"]:
                    assert "Providers:" in run(binary, prefix + [cmd, "--timeout", "1"])
                    assert "Unexpected" in run(binary, prefix + [cmd, "ignored"], False)
                for args in [["add", "openai"], ["login", "openai", "--no-browser"]]:
                    assert run(binary, prefix + args + ["--help"]) == help_text
                for tail in [[], [""], [" \t"], ["0"], ["nan"], ["inf"], ["--no-browser"]]:
                    for command in [["status"], ["show"], ["login", "invalid"], ["add", "invalid", "fixture"]]:
                        assert "--timeout" in run(binary, prefix + command + ["--timeout"] + tail, False)
                for args in [["add", "", "fixture"], ["add", "openai", ""], ["add", "openai", "   "],
                             ["add", "openai"], ["add", "openai", "--timeout", "1"], ["login", " "]]:
                    run(binary, prefix + args, False)
        else:
            for flag in (["--model", "-m", "--api"] if binary == "ai-cli" else ["--model", "--api"]):
                for tail in [[], [""], [" \t"], ["--stream"]]:
                    output = run(binary, ["query", flag] + tail, False)
                    assert ("--api" if flag == "--api" else "--model") in output
                assert run(binary, [flag, "--help"]) == help_text
    for mode in ["--config", "--version"]:
        for tail in [["--model"], ["--model", " "], ["--api", "invalid"], ["-m="]]:
            run("ai-cli", [mode, *tail], False)
    assert "--model" in run("gpt5cli", ["--model", "unknown", "query"], False)
    credentials = Path(home) / ".tachikoma" / "credentials"
    assert not credentials.exists()
    if sys.platform == "darwin":
        # The network-denied process must still save a syntactically valid credential.
        args = ["config", "add", "openai"]
        output = run("tachikoma", [*args, "synthetic-fixture", "--timeout", "1"])
        assert "[warn] Stored" in output
        original = credentials.read_bytes()
        assert b"synthetic-fixture" in original
        for value in ["", " ", "--timeout", "--help"]:
            run("tachikoma", [*args, value], success=value == "--help")
            assert credentials.read_bytes() == original
    print("CLI usage, option validation and profile checks passed")


if __name__ == "__main__":
    with tempfile.TemporaryDirectory() as directory:
        main(Path(sys.argv[1]).resolve(), directory)


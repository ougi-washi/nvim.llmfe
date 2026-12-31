"""Optional offline two-edit smoke test, with a user-supplied GGUF model."""

from pathlib import Path
import http.client
import json
import os
import shutil
import socket
import subprocess
import sys
import tempfile
import time

model = Path(sys.argv[1]).resolve(strict=True)
adapter = sys.argv[2] if len(sys.argv) > 2 else "local"
assert adapter in ("local", "pi")
with tempfile.TemporaryDirectory(prefix="llmfe-model-") as temp:
    with socket.socket() as sock:
        sock.bind(("127.0.0.1", 0))
        port = sock.getsockname()[1]
    url = f"http://127.0.0.1:{port}/v1"
    env = dict(
        PATH=os.environ["PATH"],
        HOME=temp,
        LANG="C.UTF-8",
        NVIM_LOG_FILE=os.devnull,
        LLMFE_LIVE_PROVIDER=adapter,
        LLMFE_LIVE_URL=url,
    )
    if adapter == "pi":
        agent = Path(temp) / ".pi" / "agent"
        agent.mkdir(parents=True)
        endpoint = dict(
            baseUrl=url,
            apiKey="local-test",
            api="openai-completions",
            models=[dict(id="example", name="example", contextWindow=32768, maxTokens=2048, reasoning=False)],
        )
        (agent / "settings.json").write_text(
            json.dumps(
                {
                    "compaction": {"reserveTokens": 512, "keepRecentTokens": 2048},
                }
            )
        )
        (agent / "models.json").write_text(json.dumps({"providers": {"inline": endpoint}}))
    log = Path(temp) / "llama.log"
    with log.open("wb") as output:
        server = subprocess.Popen(
            [
                shutil.which("llama-server"),
                "--offline",
                "--no-webui",
                "--host",
                "127.0.0.1",
                "--port",
                str(port),
                "-m",
                str(model),
                "--alias",
                "example",
                "-ngl",
                "0",
                "-c",
                "32768" if adapter == "pi" else "4096",
                "-t",
                "4",
                "-np",
                "1",
                "--reasoning",
                "off",
                "--no-warmup",
                "--temp",
                "0",
                "--seed",
                "23",
            ],
            cwd=temp,
            env=env,
            stdout=output,
            stderr=output,
        )
        try:
            for _ in range(300):
                if server.poll() is not None:
                    raise RuntimeError(log.read_text()[-1800:])
                conn = http.client.HTTPConnection("127.0.0.1", port, timeout=2)
                try:
                    conn.request("GET", "/health")
                    if conn.getresponse().status == 200:
                        break
                except OSError:
                    pass
                finally:
                    conn.close()
                time.sleep(0.1)
            else:
                raise TimeoutError("model loading")
            subprocess.run(
                [
                    "nvim",
                    "--headless",
                    "-u",
                    "NONE",
                    "-i",
                    "NONE",
                    "-n",
                    "--cmd",
                    "set rtp+=.",
                    "-l",
                    "tests/live.lua",
                ],
                check=True,
                env=env,
                timeout=200,
            )
        except subprocess.CalledProcessError:
            print(log.read_text()[-1000:])
            raise
        finally:
            server.terminate()
            try:
                server.wait(timeout=8)
            except subprocess.TimeoutExpired:
                server.kill()
                server.wait()

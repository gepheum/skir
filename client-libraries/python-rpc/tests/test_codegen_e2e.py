import importlib
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

import skir

import skir_rpc


class PythonStreamingCodegenE2ETest(unittest.IsolatedAsyncioTestCase):
    async def test_generated_streaming_methods_over_skir_rpc(self) -> None:
        repo_root = Path(__file__).resolve().parents[3]
        skir_cli = repo_root / "packages" / "compiler" / "dist" / "compiler.js"
        node_bin = shutil.which("node")
        if node_bin is None or not skir_cli.exists():
            self.skipTest("Skir compiler CLI (node + dist/compiler.js) not available")

        with tempfile.TemporaryDirectory(prefix="skir-py-codegen-e2e-") as tmp:
            tmp_path = Path(tmp)
            (tmp_path / "skir-src").mkdir()
            (tmp_path / "skir.yml").write_text(
                "\n".join(
                    [
                        "generators:",
                        "  - mod: skir-python-gen",
                        "    outDir: ./skirout",
                        "    config: {}",
                        "",
                    ]
                ),
                encoding="utf-8",
            )
            (tmp_path / "skir-src" / "stream_demo.skir").write_text(
                "\n".join(
                    [
                        "struct CountReq {",
                        "  count: int32;",
                        "}",
                        "",
                        "struct Tick {",
                        "  seq: int32;",
                        "}",
                        "",
                        "/// Unary greeting",
                        "method Greet(string): string = 300;",
                        "method Countdown(CountReq): stream Tick = 301;",
                        "method SumStream(stream int32): int32 = 302;",
                        "method EchoUpper(stream string): stream string = 303;",
                        "",
                    ]
                ),
                encoding="utf-8",
            )

            subprocess.run(
                [node_bin, str(skir_cli), "gen", "-r", str(tmp_path)],
                check=True,
                capture_output=True,
                text=True,
            )

            sys.path.insert(0, str(tmp_path))
            try:
                importlib.invalidate_caches()
                mod = importlib.import_module("skirout.stream_demo_skir")

                self.assertIsInstance(mod.Greet, skir.Method)
                self.assertFalse(mod.Greet.request_stream)
                self.assertFalse(mod.Greet.response_stream)

                self.assertIsInstance(mod.Countdown, skir.ResponseStreamingMethod)
                self.assertFalse(mod.Countdown.request_stream)
                self.assertTrue(mod.Countdown.response_stream)

                self.assertIsInstance(mod.SumStream, skir.RequestStreamingMethod)
                self.assertTrue(mod.SumStream.request_stream)
                self.assertFalse(mod.SumStream.response_stream)

                self.assertIsInstance(mod.EchoUpper, skir.BidiStreamingMethod)
                self.assertTrue(mod.EchoUpper.request_stream)
                self.assertTrue(mod.EchoUpper.response_stream)

                server = skir_rpc.RpcServer()

                async def greet(name: str, _ctx: skir_rpc.ServerCallContext) -> str:
                    return f"hello {name}"

                async def countdown(req, _ctx: skir_rpc.ServerCallContext):
                    for i in range(req.count, 0, -1):
                        yield mod.Tick(seq=i)

                async def sum_stream(reqs, _ctx: skir_rpc.ServerCallContext) -> int:
                    total = 0
                    async for val in reqs:
                        total += val
                    return total

                async def echo_upper(
                    reqs,
                    writer: skir_rpc.ServerStreamWriter[str],
                    _ctx: skir_rpc.ServerCallContext,
                ) -> None:
                    async for msg in reqs:
                        await writer.write(msg.upper())

                server.add_method(mod.Greet, greet)
                server.add_method(mod.Countdown, countdown)
                server.add_method(mod.SumStream, sum_stream)
                server.add_method(
                    mod.EchoUpper,
                    skir_rpc.using_stream_writer(echo_upper, high_water_mark=4),
                )

                addr = await server.listen(port=0)
                simple = skir.SimpleRpcClient(addr.url)
                client = skir_rpc.StreamingRpcClient(addr.url)
                try:
                    self.assertEqual(
                        await simple.invoke_remote_async(mod.Greet, "world"),
                        "hello world",
                    )
                    self.assertEqual(
                        await client.invoke_remote(mod.Greet, "rpc"),
                        "hello rpc",
                    )

                    ticks = [
                        t.seq
                        async for t in client.invoke_remote(
                            mod.Countdown, mod.CountReq(count=3)
                        )
                    ]
                    self.assertEqual(ticks, [3, 2, 1])

                    async def numbers():
                        for n in (5, 15, 22):
                            yield n

                    self.assertEqual(
                        await client.invoke_remote(mod.SumStream, numbers()),
                        42,
                    )

                    async def phrases():
                        for p in ("alpha", "beta"):
                            yield p

                    upper = [
                        item
                        async for item in client.invoke_remote(mod.EchoUpper, phrases())
                    ]
                    self.assertEqual(upper, ["ALPHA", "BETA"])
                finally:
                    await client.close()
                    await server.shutdown(grace_period_secs=0.1)
            finally:
                sys.path.remove(str(tmp_path))
                sys.modules.pop("skirout.stream_demo_skir", None)
                sys.modules.pop("skirout", None)


if __name__ == "__main__":
    unittest.main()

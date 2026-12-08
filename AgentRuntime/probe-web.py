#!/usr/bin/env python3
"""Check the bundled Web profile, editor MCP handoff, and project workspace."""
import argparse
import http.cookiejar
import http.server
import json
from pathlib import Path
import queue
import subprocess
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

from probe import FIXTURE_KEY, Fixture, ROOT, STAGED, read_lines


class EditorFixture(Fixture):
    def do_POST(self):
        if self.path == "/movie-agent":
            self.path = "/editor"
        super().do_POST()


def check_frontend(launch_url, project_name, restoring=False):
    from playwright.sync_api import TimeoutError, expect, sync_playwright

    with sync_playwright() as playwright:
        browser = playwright.chromium.launch()
        page = browser.new_page(viewport={"width": 540, "height": 900})
        page.goto(launch_url, timeout=25_000)
        composer = page.locator('[data-composer-input="true"]')
        composer.wait_for(timeout=25_000)
        notice = page.get_by_role("button", name="Continue", exact=True)
        try:
            notice.click(timeout=5_000)
        except TimeoutError:
            pass
        expect(composer).to_be_editable(timeout=15_000)
        expect(page.get_by_role("button", name="Choose workspace")).to_have_count(0)
        expect(page.get_by_role("button", name="Add workspace")).to_have_count(0)
        expect(page.get_by_role("button", name="Select model", exact=False)).to_be_visible(timeout=20_000)
        project_prompt = f"Read the current project and give its title. Probe: {project_name}."
        if restoring:
            expect(page.get_by_text(project_prompt, exact=True)).to_be_visible(timeout=15_000)
            expect(page.get_by_text("Verified FixtureProject.")).to_be_visible()
            browser.close()
            return
        assert page.get_by_role("button", name="Access mode", exact=False).is_visible()
        menu = page.get_by_role("button", name="Add files or run commands")
        assert menu.is_visible()
        menu.click()
        for name in ("AddFile", "Goal", "Plan", "Feedback", "Compact", "Permission", "Model", "Export"):
            expect(page.locator("body")).to_contain_text(name, timeout=8_000)
        print("PASS official reference and command menu shows file, goal, plan, feedback, compact, permission, model and export.")
        page.keyboard.press("Escape")
        composer.click()
        composer.press_sequentially("/movie-cut", delay=25)
        expect(page.locator("body")).to_contain_text("movie-cut-preview", timeout=8_000)
        print("PASS project skill discovered by official slash picker.")
        page.keyboard.press("Escape")
        composer.press("Meta+a")
        composer.press("Backspace")
        composer.press_sequentially(project_prompt)
        page.get_by_role("button", name="Send message").click(timeout=5_000)
        try:
            page.get_by_text("Verified FixtureProject.").wait_for(timeout=15_000)
        except Exception:
            print("After submit:", " ".join(page.locator("body").inner_text().split())[-1300:], EditorFixture.calls)
            raise
        page.reload(timeout=25_000)
        expect(page.get_by_text("Verified FixtureProject.")).to_be_visible(timeout=15_000)
        expect(page.get_by_role("button", name="Choose workspace")).to_have_count(0)
        print("PASS project chat opens automatically and is restored after reload without a picker.")
        with page.expect_download(timeout=15_000) as archive:
            composer.click()
            composer.press_sequentially("/export", delay=25)
            page.keyboard.press("Enter")
            submit = page.get_by_role("button", name="Send message")
            if submit.is_enabled():
                submit.click(timeout=5_000)
        assert archive.value.suggested_filename.endswith(".zip")
        assert archive.value.failure() is None
        print("PASS official /export downloaded the completed session ZIP.")
        browser.close()


def run(editor_port, root, project_name, frontend=False, restoring=False):
    workspace = root / project_name
    root.mkdir(exist_ok=True)
    workspace.mkdir(exist_ok=True)
    if frontend:
        # This test lives inside the user's repository tree. Its workspace
        # must be its own project root, like the application's private cwd.
        subprocess.run(["git", "init", "-q", str(workspace)], check=True)
        skill = workspace / ".agents" / "skills" / "movie-cut-preview"
        skill.mkdir(parents=True, exist_ok=True)
        (skill / "SKILL.md").write_text("---\nname: movie-cut-preview\ndescription: Verify the current movie cut.\n---\nRead the current project metadata.\n")
    inbox = queue.Queue()
    env = {
        "PATH": "/usr/bin:/bin", "HOME": str(root), "DSH_HOME": str(root / "dsh"),
        "DSH_TELEMETRY_DISABLED": "1", "DSH_PERMISSION_MODE": "read-only",
        "DEEPSEEK_API_KEY": FIXTURE_KEY, "DEEPSEEK_BASE_URL": f"http://127.0.0.1:{editor_port}",
        "AIYOUMOVIE_MCP_URL": f"http://127.0.0.1:{editor_port}/movie-agent",
        "DSH_AIYOUMOVIE_MCP_TOKEN": "editor-fixture", "AIYOUMOVIE_PROJECT_TITLE": project_name,
        "AIYOUMOVIE_LOCALE": "en",
    }
    runtime_log = root / "runtime.log"
    EditorFixture.calls.clear()
    with runtime_log.open("w+") as log:
        process = subprocess.Popen([
            STAGED / "bin/node", STAGED / "node_modules/@deepseek-ai/dsh/lib/bin.js",
            "--profile", "web", "--patch", ROOT / "movie-web.patch.yml",
            "--no-open", "--host", "127.0.0.1", "--port", "0"
        ], cwd=workspace, env=env, stdin=subprocess.DEVNULL,
            stdout=subprocess.PIPE, stderr=log, text=True)
        threading.Thread(target=read_lines, args=(process.stdout, inbox), daemon=True).start()
        try:
            while True:
                line = inbox.get(timeout=25)
                if line is None:
                    raise RuntimeError("Bundled DSH exited before the Web readiness signal.")
                if line.startswith("dsh web: "):
                    url = urllib.parse.urlsplit(line.removeprefix("dsh web: ").strip())
                    break
            assert url.scheme == "http" and url.hostname == "127.0.0.1" and url.port
            assert len(urllib.parse.parse_qs(url.query).get("token", [])) == 1

            origin = f"http://{url.netloc}/"
            try:
                urllib.request.urlopen(origin, timeout=5)
                raise AssertionError("The Web interface admitted an unauthenticated browser.")
            except urllib.error.HTTPError as error:
                assert error.code == 401, error.code

            browser = urllib.request.build_opener(urllib.request.HTTPCookieProcessor(http.cookiejar.CookieJar()))
            with browser.open(url.geturl(), timeout=10) as response:
                assert response.status == 200
                assert response.url == origin
                html = response.read().decode()
            assert "__DSH_BOOT__" in html
            assert "editor-fixture" not in html
            assert url.query not in html

            binding_route = urllib.parse.urljoin(origin, "aiyoumovie/project-workspace")
            try:
                urllib.request.urlopen(binding_route, timeout=5)
                raise AssertionError("The project workspace endpoint admitted an unauthenticated browser.")
            except urllib.error.HTTPError as error:
                assert error.code == 401, error.code
            with browser.open(binding_route, timeout=8) as response:
                binding = json.load(response)
            assert binding["workspaceId"]

            deadline = time.monotonic() + 12
            while EditorFixture.calls["tools/list"] < 1 and time.monotonic() < deadline:
                time.sleep(0.05)
            assert EditorFixture.calls["tools/list"] == 1, EditorFixture.calls
            manifests = list((root / "dsh" / "storages").rglob("*.json"))
            assert any(project_name in path.read_text() and binding["workspaceId"] in path.read_text()
                       and str(workspace.resolve()) in path.read_text() for path in manifests)
            print("PASS bundled Web UI, private launch cookie, editor MCP discovery, project workspace.")
            if frontend:
                check_frontend(url.geturl(), project_name, restoring=restoring)
                if restoring:
                    assert EditorFixture.calls["model"] == 0, EditorFixture.calls
                else:
                    assert EditorFixture.calls["tools/call"] == 1, EditorFixture.calls
                    assert EditorFixture.calls["model"] >= 2, EditorFixture.calls
                    print("PASS official Web composer sent a prompt, called editor MCP, and displayed the verified reply.")
            return binding["workspaceId"]
        except Exception:
            log.seek(0)
            print(log.read()[-5000:].replace(url.geturl(), "[private launch URL]") if "url" in locals() else log.read()[-5000:])
            raise
        finally:
            process.terminate()
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                process.kill()
                process.wait()


if __name__ == "__main__":
    parser = argparse.ArgumentParser()
    parser.add_argument("--frontend", action="store_true", help="Test the official browser composer with Playwright.")
    args = parser.parse_args()
    with http.server.ThreadingHTTPServer(("127.0.0.1", 0), EditorFixture) as server:
        threading.Thread(target=server.serve_forever, daemon=True).start()
        with tempfile.TemporaryDirectory(prefix=".stage.web-probe.", dir=ROOT.parents[1]) as directory:
            test_root = Path(directory).resolve()
            first = run(server.server_port, test_root / "first", "测试剪辑甲", frontend=args.frontend)
            second = run(server.server_port, test_root / "second", "测试剪辑乙", frontend=args.frontend)
            assert first != second
            print("PASS separate editor projects use separate DSH workspace identities.")
            if args.frontend:
                old = run(server.server_port, test_root / "first", "测试备用工作区", frontend=True)
                restored = run(server.server_port, test_root / "first", "测试剪辑甲", frontend=True, restoring=True)
                assert restored == first and restored != old
                print("PASS the current project restores its own history even with a newer alternate workspace registered.")

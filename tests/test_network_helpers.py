import importlib.util
import pathlib
from importlib.machinery import SourceFileLoader
import unittest
from unittest.mock import patch


ROOT = pathlib.Path(__file__).resolve().parents[1]


def load_module(name, path):
    loader = SourceFileLoader(name, str(ROOT / path))
    spec = importlib.util.spec_from_loader(name, loader)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


wallpaper = load_module("wallpaper_ocs", "assets/wallpaper/ncz-wallpaper-ocs")
ghsync = load_module("ghsync", "tools/github-sync/ghsync.py")


class Response:
    headers = {"Link": '<https://other.invalid/page>; rel="next"'}

    def __enter__(self):
        return self

    def __exit__(self, *args):
        return False

    def read(self):
        return b"[]"


class NetworkHelperTests(unittest.TestCase):
    def test_remote_url_validation(self):
        for url in ("file:///etc/passwd", "http://127.0.0.1/image", "https://localhost/image"):
            with self.subTest(url=url), self.assertRaises(SystemExit):
                wallpaper.validate_fetch_url(url)
        wallpaper.validate_fetch_url("https://cdn.example.org/image.png")

    def test_xml_rejects_entity_declarations(self):
        with patch.object(wallpaper, "fetch_bytes", return_value=(b"<!DOCTYPE x><x/>", "https://api.example.org")):
            with self.assertRaises(SystemExit):
                wallpaper.fetch_xml("https://api.example.org")

    def test_pagination_stays_on_configured_origin(self):
        client = ghsync.Ctx.__new__(ghsync.Ctx)
        client.gh_api = "https://api.example.org"
        client.token = lambda: ""
        with patch.object(ghsync.urllib.request, "urlopen", return_value=Response()):
            with self.assertRaises(ghsync.Fatal):
                client.gh_api_get("/repos/example")


if __name__ == "__main__":
    unittest.main()

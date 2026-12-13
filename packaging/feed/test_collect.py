import os
import unittest
from unittest.mock import patch

from collect import get_release


class ReleaseLookupTest(unittest.TestCase):
    def test_release_lookup_uses_optional_token_only_for_github_api(self):
        for env, expected in (({}, None), ({"GH_TOKEN": "fixture-token"}, "Bearer fixture-token")):
            with self.subTest(authenticated=bool(env)):
                with patch.dict(os.environ, env, clear=True), patch("collect.urllib.request.urlopen") as open_url:
                    response = open_url.return_value.__enter__.return_value
                    response.read.return_value = b'{"tag_name":"v26.27"}'
                    self.assertEqual(get_release()["tag_name"], "v26.27")
                    request = open_url.call_args.args[0]
                    self.assertEqual(request.full_url, "https://api.github.com/repos/supermarsx/desk-switcheroo/releases/latest")
                    self.assertEqual(request.get_header("Authorization"), expected)

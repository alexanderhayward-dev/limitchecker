import json
import pathlib
import subprocess
import unittest


PROJECT_ROOT = pathlib.Path(__file__).parents[1]
PROBE_PATH = PROJECT_ROOT / ".build" / "debug" / "LimitProbe"


class LimitParserTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        if not PROBE_PATH.exists():
            subprocess.run(
                ["swift", "build", "--product", "LimitProbe"],
                cwd=PROJECT_ROOT,
                check=True,
            )

    def parse(self, service, text):
        completed = subprocess.run(
            [str(PROBE_PATH), "--parse-output", service],
            input=text,
            capture_output=True,
            text=True,
            check=True,
        )
        return json.loads(completed.stdout)["results"][0]

    def test_parses_claude_usage_without_spacing_after_percent(self):
        result = self.parse(
            "claude",
            """
            Current session
            ████████ 19%used
            Resets 12pm (Europe/Berlin)
            Current week (all models)
            ███████ 18%used
            Resets Sep 10 at 2am (Europe/Berlin)
            +50% weekly limits promo
            """
        )

        self.assertTrue(result["ok"])
        self.assertEqual([window["percent_left"] for window in result["windows"]], [81, 82])
        self.assertEqual(result["windows"][1]["resets"], "Sep 10 at 2am (Europe/Berlin)")

    def codex_answer(self, primary=None, secondary=None):
        return json.dumps({
            "id": 2,
            "result": {
                "accountId": "account-to-keep-private",
                "rateLimits": {"limitId": "codex", "primary": primary, "secondary": secondary},
            },
        })

    def test_parses_codex_rate_limits(self):
        result = self.parse("codex", self.codex_answer(
            primary={"usedPercent": 11, "windowDurationMins": 300, "resetsAt": 1789467011},
            secondary={"usedPercent": 2, "windowDurationMins": 10080, "resetsAt": 1789967411},
        ))

        self.assertTrue(result["ok"])
        self.assertEqual(result["windows"], [
            {"name": "5h limit", "percent_used": 11, "percent_left": 89, "resets": "10:10 on 15 Sep (UTC)"},
            {"name": "Weekly limit", "percent_used": 2, "percent_left": 98, "resets": "05:10 on 21 Sep (UTC)"},
        ])

    def test_finds_the_codex_answer_among_other_lines(self):
        answer = self.codex_answer(primary={"usedPercent": 40, "windowDurationMins": 300, "resetsAt": 1789467011})
        result = self.parse("codex", "\n".join([
            "Welcome from .profile",
            '{"id":1,"result":{"userAgent":"codex"}}',
            '{"method":"account/updated","params":{}}',
            '{"id":2,"method":"server/request","params":{}}',
            answer,
        ]))

        self.assertTrue(result["ok"])
        self.assertEqual([window["percent_left"] for window in result["windows"]], [60])

    def test_names_codex_windows_by_their_length(self):
        result = self.parse("codex", self.codex_answer(
            primary={"usedPercent": 30, "windowDurationMins": 10080, "resetsAt": 1789967411},
        ))

        self.assertEqual([window["name"] for window in result["windows"]], ["Weekly limit"])

    def test_accepts_codex_windows_without_length_and_reset(self):
        result = self.parse("codex", self.codex_answer(
            primary={"usedPercent": 0, "windowDurationMins": None, "resetsAt": None},
            secondary={"usedPercent": 120},
        ))

        self.assertEqual(result["windows"], [
            {"name": "5h limit", "percent_used": 0, "percent_left": 100},
            {"name": "Weekly limit", "percent_used": 100, "percent_left": 0},
        ])

    def test_tolerates_slightly_different_codex_window_lengths(self):
        result = self.parse("codex", self.codex_answer(
            primary={"usedPercent": 30, "windowDurationMins": 299},
            secondary={"usedPercent": 40, "windowDurationMins": 10079},
        ))

        self.assertEqual([window["name"] for window in result["windows"]], ["5h limit", "Weekly limit"])

    def test_never_reports_two_codex_windows_with_one_name(self):
        result = self.parse("codex", self.codex_answer(
            primary={"usedPercent": 20, "windowDurationMins": 10080},
            secondary={"usedPercent": 5, "windowDurationMins": None},
        ))

        self.assertEqual([(w["name"], w["percent_used"]) for w in result["windows"]], [("Weekly limit", 20)])

    def test_accepts_unicode_line_separators_in_the_codex_answer(self):
        answer = json.loads(self.codex_answer(primary={"usedPercent": 40, "windowDurationMins": 300}))
        answer["result"]["rateLimitUpsell"] = {"title": "a\u2028b\u0085c"}
        result = self.parse("codex", json.dumps(answer, ensure_ascii=False))

        self.assertTrue(result["ok"])

    def test_explains_codex_errors(self):
        prefix = "failed to fetch codex rate limits: "
        cases = {
            prefix + "GET https://chatgpt.com/backend-api/wham/usage failed: 401 Unauthorized": "nicht angemeldet",
            prefix + "error sending request for url (https://chatgpt.com/backend-api/wham/usage)": "Internetverbindung",
        }
        for message, expected in cases.items():
            with self.subTest(message=message):
                result = self.parse("codex", json.dumps({"id": 2, "error": {"code": -32603, "message": message}}))

                self.assertFalse(result["ok"])
                self.assertIn(expected, result["error"])

    def test_keeps_the_codex_account_out_of_failures(self):
        result = self.parse("codex", self.codex_answer())

        self.assertFalse(result["ok"])
        self.assertNotIn("account-to-keep-private", json.dumps(result))

    def test_keeps_the_available_claude_window(self):
        result = self.parse(
            "claude",
            """
            Current session
            100% used
            Resets 12pm (Europe/Berlin)
            """,
        )

        self.assertTrue(result["ok"])
        self.assertEqual(result["windows"], [{
            "name": "Current session",
            "percent_used": 100,
            "percent_left": 0,
            "resets": "12pm (Europe/Berlin)",
        }])

    def test_reports_claude_login_requirement(self):
        result = self.parse("claude", "Please log in to continue.")

        self.assertFalse(result["ok"])
        self.assertEqual(
            result["error"],
            "Claude Code ist nicht angemeldet. Öffne Claude Code im Terminal und melde dich an.",
        )

    def test_reports_claude_expired_login(self):
        for output in (
            "OAuth token revoked · Please run /login",
            "OAuth refresh token is no longer valid; run /login to re-authenticate",
            "Your session expired, run /login to renew",
        ):
            with self.subTest(output=output):
                result = self.parse("claude", output)

                self.assertFalse(result["ok"])
                self.assertIn("nicht angemeldet", result["error"])

    def test_reports_codex_login_requirement(self):
        result = self.parse("codex", json.dumps({
            "id": 2,
            "error": {"code": -32600, "message": "codex account authentication required to read rate limits"},
        }))

        self.assertFalse(result["ok"])
        self.assertEqual(
            result["error"],
            "Codex ist nicht angemeldet. Öffne Codex im Terminal und melde dich an.",
        )

    def test_reports_unrecognized_output_with_next_step(self):
        result = self.parse("codex", "Codex is starting up")

        self.assertFalse(result["ok"])
        self.assertEqual(
            result["error"],
            "Codex hat keine erkennbaren Nutzungsdaten geliefert. Prüfe /status im Terminal.",
        )


if __name__ == "__main__":
    unittest.main()

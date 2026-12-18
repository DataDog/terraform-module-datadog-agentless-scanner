import pathlib
import subprocess
import unittest

HERE = pathlib.Path(__file__).resolve().parent


class GcpWifTemplateTests(unittest.TestCase):
    def test_wif_onboarding_script_syntax_valid(self):
        script = HERE / "wif_onboarding_enable.sh"
        res = subprocess.run(["bash", "-n", str(script)], capture_output=True, text=True)
        self.assertEqual(res.returncode, 0, res.stderr)

    def test_startup_script_supports_both_wif_and_secret_manager_modes(self):
        tpl = (HERE / "modules" / "instance" / "startup-script.sh.tftpl").read_text(encoding="utf-8")
        self.assertIn('datadog_org_uuid != ""', tpl)
        self.assertIn("ENC[wif_intake_key]", tpl)
        self.assertIn("ENC[//secretmanager.googleapis.com/${api_key_secret_id}]", tpl)
        self.assertIn("/api/v2/intake-key", tpl)
        self.assertIn("Authorization", tpl)
        self.assertIn("Delegated oidc-", tpl)


if __name__ == "__main__":
    unittest.main()

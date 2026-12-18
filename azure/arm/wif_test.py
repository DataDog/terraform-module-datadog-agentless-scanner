import json
import pathlib
import subprocess
import unittest

HERE = pathlib.Path(__file__).resolve().parent


class AzureArmWifTests(unittest.TestCase):
    def test_shell_scripts_syntax_valid(self):
        for name in ("install.sh", "setup-entra-wif-app.sh"):
            res = subprocess.run(["bash", "-n", str(HERE / name)], capture_output=True, text=True)
            self.assertEqual(res.returncode, 0, f"{name}: {res.stderr}")

    def test_bicep_and_ps1_contain_wif_mode_and_keep_api_keys_default(self):
        bicep = (HERE / "main.bicep").read_text(encoding="utf-8")
        self.assertIn("param authenticationMode string = 'api_keys'", bicep)
        self.assertIn("param datadogOrgUUID string = ''", bicep)
        self.assertIn("param wifAzureAppAudience string = ''", bicep)

        ps1 = (HERE / "agentless-api-call.ps1").read_text(encoding="utf-8")
        self.assertIn("/api/v2/delegated-token", ps1)
        self.assertIn("Delegated oidc-", ps1)
        self.assertIn("Authorization", ps1)

    def test_compiled_arm_json_valid_if_present(self):
        arm = json.loads((HERE / "main.json").read_text(encoding="utf-8"))
        self.assertIn("authenticationMode", arm["parameters"])
        self.assertEqual(arm["parameters"]["authenticationMode"]["defaultValue"], "api_keys")
        self.assertIn("wifAzureAppAudience", arm["parameters"])


if __name__ == "__main__":
    unittest.main()

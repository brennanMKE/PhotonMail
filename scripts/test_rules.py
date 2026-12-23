"""Shows that each rule in check_rules.py fails when it is broken."""

import copy
import unittest

from check_rules import package_problems, source_problems, test_run_problems


def target(name, *dependencies, kind="regular"):
    return {"name": name, "type": kind, "dependencies": [{"byName": [d, None]} for d in dependencies]}


GOOD = {
    "dependencies": [{"sourceControl": [{"identity": "photonhttp"}]}],
    "products": [{"name": "PhotonMail", "targets": ["PhotonMail"]}],
    "targets": [
        target("MailCore"), target("MailTransport", "MailCore"), target("IMAP", "MailTransport"),
        target("Policy", "MailCore"), target("Outbox", "Policy"), target("SMTP", "Outbox"),
        target("AgentInterface", "Policy"), target("PhotonMail", "SMTP", "AgentInterface"),
        target("MailTestSupport", "HTTPTestSupport"),
        target("SMTPTests", "SMTP", "MailTestSupport", kind="test"),
    ],
}


class PackageRules(unittest.TestCase):
    def broken(self, name, dependency):
        package = copy.deepcopy(GOOD)
        for item in package["targets"]:
            if item["name"] == name:
                item["dependencies"].append({"byName": [dependency, None]})
        return package_problems(package)

    def test_good_package(self):
        self.assertEqual(package_problems(GOOD), [])

    def test_new_package_dependency(self):
        package = copy.deepcopy(GOOD)
        package["dependencies"].append({"fileSystem": [{"identity": "other"}]})
        self.assertEqual(package_problems(package), ["package dependency not allowed: other"])

    def test_direct_edge(self):
        self.assertIn("AgentInterface must not depend on Outbox", self.broken("AgentInterface", "Outbox"))

    def test_indirect_edge(self):
        self.assertIn("AgentInterface must not depend on IMAP", self.broken("Policy", "IMAP"))

    def test_second_user_of_smtp(self):
        self.assertIn("only PhotonMail may depend on SMTP, not IMAP", self.broken("IMAP", "SMTP"))

    def test_test_support_in_shipped_target(self):
        for support in ("MailTestSupport", "HTTPTestSupport"):
            self.assertIn("IMAP ships and must not depend on test support", self.broken("IMAP", support))

    def test_test_support_in_product(self):
        package = copy.deepcopy(GOOD)
        package["products"][0]["targets"].append("MailTestSupport")
        self.assertEqual(package_problems(package), ["product PhotonMail must not contain MailTestSupport"])

    def test_renamed_target(self):
        package = copy.deepcopy(GOOD)
        package["targets"] = [t for t in package["targets"] if t["name"] != "Policy"]
        self.assertTrue(any("Policy is missing" in p for p in package_problems(package)))


class SourceRules(unittest.TestCase):
    def test_policy_imports(self):
        self.assertEqual(source_problems({"Policy/A.swift": "package import MailCore\n"}), [])
        for line in ("import Foundation", "public import HTTPCore", "@preconcurrency import Darwin", "import struct Foundation.URL"):
            self.assertEqual(len(source_problems({"Policy/A.swift": line})), 1, line)

    def test_forbidden_code(self):
        for line in ("DispatchQueue.main.async {}", "import Dispatch", "Thread.sleep(1)", "Thread { }", "Task.detached {}",
                     "import Security", "SecItemAdd(q, nil)"):
            self.assertEqual(len(source_problems({"IMAP/A.swift": line})), 1, line)

    def test_comments_are_ignored(self):
        self.assertEqual(source_problems({"IMAP/A.swift": "/// Never use DispatchQueue.\n"}), [])


class TestRunRules(unittest.TestCase):
    def test_output(self):
        good = "✔ Test run with 2 tests in 0 suites passed after 1 seconds.\n"
        self.assertEqual(test_run_problems(good, 1), [])
        self.assertEqual(len(test_run_problems("Build complete!", 1)), 1)
        self.assertEqual(len(test_run_problems(good, 2)), 1)
        self.assertEqual(len(test_run_problems(good.replace("2 tests", "0 tests"), 1)), 1)
        self.assertEqual(len(test_run_problems(good + "➜ Test slow() skipped.\n", 1)), 1)


if __name__ == "__main__":
    unittest.main()

"""Shows that each rule in check_rules.py fails when it is broken."""

import copy
import unittest

from check_rules import (approval_problems, ledger_problems, owner_problems, package_problems, source_problems, test_run_problems,
                         waiting_problems, without_comments)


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

    def test_second_user_of_sign_in(self):
        for name in ("AgentInterface", "Outbox", "PhotonMailCommand"):
            package = copy.deepcopy(GOOD)
            package["targets"].append(target("PhotonMailCommand"))
            next(t for t in package["targets"] if t["name"] == name)["dependencies"].append({"product": ["OpenIDConnect", "PhotonHTTP", None, None]})
            self.assertEqual(package_problems(package), [f"only PhotonMail may sign people in, not {name}"])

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


class OwnerRules(unittest.TestCase):
    def test_nobody_else_plays_the_owner(self):
        for line in ("let proof = OwnerProof(id: id, digest: digest)", "let proof: OwnerProof = .init(id: id, digest: digest)",
                     "typealias Proof = OwnerProof", "try await ledger.resume()", "let go = ledger.resume", "try await ledger\n    .resume ( )",
                     "try await self.resume()"):
            for path in ("PhotonMail/A.swift", "PhotonMailCommand/A.swift", "Outbox/A.swift", "SMTPTests/A.swift", "PhotonMailTests/A.swift"):
                self.assertEqual(len(owner_problems({path: line})), 1, f"{path}: {line}")
            self.assertEqual(owner_problems({"OutboxTests/A.swift": line}), [])

    def test_the_one_place(self):
        place = "PhotonMail/People/OwnerDecisions.swift"
        proof, resume = "try await outbox.approve(OwnerProof(id: item.id, digest: digest, person: person))", "do { try await ledger.resume() }"
        self.assertEqual(owner_problems({place: proof + "\n" + resume}), [])
        for more in (proof, resume, "let proof: OwnerProof", "let make = OwnerProof.init", "let go = ledger.resume", "typealias Proof = OwnerProof"):
            self.assertEqual(len(owner_problems({place: "\n".join((proof, resume, more))})), 1, more)
        # The same words in another file are still wrong, also in a file of the same name.
        for path in ("PhotonMail/People/PeoplePages.swift", "PhotonMailCommand/People/OwnerDecisions.swift", "PhotonMailTests/OwnerDecisions.swift"):
            self.assertEqual(len(owner_problems({path: proof + "\n" + resume})), 2)

    def test_no_other_way_to_approve(self):
        for line in ("try await outbox.approve(.init(id: id, digest: digest, person: person))", "let approve = outbox.approve",
                     "try await outbox\n    .approve ( .init(id: id) )", "try await people.outbox?.approve(proof)", "items().outbox.approve(make())"):
            for path in ("PhotonMail/People/PeoplePages.swift", "PhotonMail/People/OwnerDecisions.swift", "PhotonMailTests/A.swift"):
                self.assertEqual(len(owner_problems({path: line})), 1, f"{path}: {line}")
        cases = ("case .approve(let message, let digest): 1\ncase .send, .approve, .continueSending: true\n"
                 "action = .approve(message: id)\nrecord(.approve(to: people), .allowed)\nreturn .approve")
        self.assertEqual(owner_problems({"PhotonMail/A.swift": cases}), [])

    def test_strings_hide_nothing(self):
        approve = "outbox.approve(.init(id: id))"
        for line in (f'open("https://example.com"); {approve}', f'open(#"a"//"#); {approve}', f'let a = "\\\\"; open("//"); {approve}',
                     f'open("\\(name("//"))//"); {approve}', f'"https://\\({approve})"', f'"""\nhttps:// \\({approve})\n"""',
                     f'/* // */ {approve}', f'/* /* */ " */ {approve}', f'let r = /"/; open("a//b"); {approve}', f'let r = #/\n"//"\n/#; {approve}'):
            self.assertEqual(len(owner_problems({"PhotonMail/A.swift": line})), 1, line)

    def test_what_is_allowed(self):
        for line in ("continuation.resume(returning: 1)", "continuation.resume(throwing: error)", "waiter.resume(with: result)",
                     "/// Never make an OwnerProof or call resume()."):
            self.assertEqual(owner_problems({"PhotonMail/A.swift": line}), [])
        declarations = "struct OwnerProof: ~Copyable {}\nfunc approve(_ proof: consuming OwnerProof) {}\nfunc resume() async {}\ntry file.resume()"
        self.assertEqual(owner_problems({"Outbox/A.swift": declarations}), [])
        self.assertEqual(len(owner_problems({"PhotonMail/A.swift": declarations})), 2)


class ApprovalRules(unittest.TestCase):
    FRESH, SITE = "PhotonMail/People/FreshSignIn.swift", "PhotonMail/People/PeopleSite.swift"

    def test_only_one_file_makes_a_fresh_sign_in(self):
        good = "import OpenIDConnect\n    private init?(_ approval: Approval) {\n        await signIn.requestApproval(of: text)"
        self.assertEqual(approval_problems({self.FRESH: good}), [])
        for more in ("    init(id: String) {", "let approval = Approval(id: id)", "let approval: Approval = Approval.init(id: id)",
                     "extension FreshSignIn {}"):
            self.assertTrue(approval_problems({self.FRESH: good + "\n" + more}), more)
        self.assertEqual(len(approval_problems({self.FRESH: good.replace("private ", "")})), 1)

    def test_nobody_else_touches_approvals(self):
        site = "import OpenIDConnect\nSignIn(approved: FreshSignIn.receiver(at: people.now) { fresh in use(fresh) })"
        self.assertEqual(approval_problems({self.SITE: site}), [])
        self.assertEqual(len(approval_problems({"PhotonMail/A.swift": site})), 2)
        for line in ("SignIn(approved: { approval in use(approval) })", "let approval = Approval(id: id)", "signIn.requestApproval(of: text)",
                     "FreshSignIn.receiver(use)", "extension FreshSignIn {}", "typealias A = OpenIDConnect.Approval"):
            for path in ("PhotonMail/A.swift", self.SITE, "PhotonMailCommand/A.swift"):
                self.assertEqual(len(approval_problems({path: "import OpenIDConnect\n" + line})), 1, f"{path}: {line}")
        # The setting of a role has the same name.
        self.assertEqual(approval_problems({"Policy/A.swift": "let approval: Approval = .always"}), [])


class Comments(unittest.TestCase):
    def test_only_comments_go(self):
        for text, code in (("a // b", "a "), ("a /* b\n/* c */ d */ e", "a  \n e"), ('"a" // "b', '"a" '), ('"//" // b\nc', '"//" \nc'),
                           ('"""\n// a\n""" // b', '"""\n// a\n""" '), ('#"\\"# // a', '#"\\"# '), ("a / b // c", "a / b // c")):
            self.assertEqual(without_comments(text), code, text)


class LedgerRules(unittest.TestCase):
    def test_only_the_command_makes_one(self):
        for line, allowed in (("try await SendLedger.create(folder: f)", "PhotonMail/Sending/LedgerSetup.swift"),
                              ("try await LedgerSetup\n    .create(in: f)", "PhotonMailCommand/CreateLedgerCommand.swift"),
                              ("exit(await CreateLedgerCommand.run(path: p))", "PhotonMailCommand/PhotonMailCommand.swift")):
            self.assertEqual(ledger_problems({allowed: line}), [])
            self.assertEqual(len(ledger_problems({allowed: line + "\n" + line})), 1)
            self.assertEqual(len(ledger_problems({"PhotonMailCommand/ConfiguredServer.swift": line})), 1, line)
        self.assertEqual(ledger_problems({"PhotonMail/A.swift": "/// Never call SendLedger.create(folder:)."}), [])


class WaitingRules(unittest.TestCase):
    def test_a_wait_must_end(self):
        for line in ("while !isReady { await Task.yield() }", "    await Task.yield()", "while a { for _ in 0..<n { b() }; await Task.yield() }"):
            self.assertEqual(len(waiting_problems({"ATests/A.swift": line})), 1, line)
        for line in ("while !isReady { try await pause() }", "for _ in 0..<50 { await Task.yield() }", "/// Not `Task.yield()`."):
            self.assertEqual(waiting_problems({"ATests/A.swift": line}), [], line)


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

"""Project rules the compiler can't check. Run by scripts/check.sh; tested by test_rules.py."""

import functools
import re

# Targets that must not reach these others, even through a third target (docs/PLAN.md section 3).
UNREACHABLE = {
    "MailCore": {"MailTransport", "IMAP", "SMTP"},
    "Policy": {"MailTransport", "IMAP", "SMTP", "Outbox"},
    "AgentInterface": {"IMAP", "SMTP", "Outbox"},
    "Outbox": {"SMTP", "AgentInterface"},
    "MailTestSupport": {"Outbox"},
}

# The only modules a source file in these targets may import.
ALLOWED_IMPORTS = {"Policy": {"MailCore"}}

FORBIDDEN_CODE = {
    r"\bDispatchQueue\b|\bimport\s+Dispatch\b": "dispatch queues are not allowed; use tasks",
    r"\bThread\s*[.({]|\bpthread_create\b": "threads are not allowed; use tasks",
    r"\bTask\.detached\b": "detached tasks are not allowed; use structured tasks",
    r"\bimport\s+Security\b|\bSecItem\w+": "the Keychain can raise a system prompt",
}

STRING = re.compile(r'(#*)("""|")')


@functools.cache
def without_comments(text):
    """Swift code without its comments. What is in strings stays, because `\\(…)` in them is code.

    In doubt a comment stays too: it can only cause a problem that isn't one, and never hide one.
    """
    if "#/" in text:  # A long regular expression, which isn't understood here.
        return text
    code, index = [], 0
    # What is open: a string with its quote and its number signs, or the code around it with its open parentheses.
    open_parts = [("code", 0)]
    has_slash = False  # Maybe a regular expression, which can have a quote or two slashes in it.

    def copy(count):
        nonlocal index, has_slash
        piece = text[index:index + count]
        code.append(piece)
        index += len(piece)
        if "\n" in piece:
            has_slash = False

    while index < len(text):
        kind, detail = open_parts[-1]
        if kind == "string":
            quote, signs = detail
            if text.startswith("\\" + signs + "(", index):
                copy(len(signs) + 2)
                open_parts.append(("code", 1))
            elif text.startswith("\\" + signs, index):
                copy(len(signs) + 2)
            elif text.startswith(quote + signs, index):
                copy(len(quote + signs))
                open_parts.pop()
            else:
                if text[index] == "\n" and quote == '"':
                    open_parts.pop()
                copy(1)
            continue
        if text.startswith("//", index):
            end = text.find("\n", index)
            end = len(text) if end < 0 else end
            if has_slash:
                copy(end - index)
            index = end
        elif text.startswith("/*", index):
            start, depth, index = index, 1, index + 2
            while index < len(text) and depth:
                step = {"/*": 1, "*/": -1}.get(text[index:index + 2], 0)
                depth += step
                index += 2 if step else 1
            comment = text[start:index]
            code.append(comment if has_slash else " " + "\n" * comment.count("\n"))
        elif start := STRING.match(text, index):
            copy(len(start[0]))
            open_parts.append(("string", (start[2], start[1])))
        else:
            character = text[index]
            has_slash = has_slash or character == "/"
            depth = detail + {"(": 1, ")": -1}.get(character, 0)
            open_parts[-1] = ("code", depth)
            if len(open_parts) > 1 and depth == 0:
                open_parts.pop()
            copy(1)
    return "".join(code)


# What only the owner may cause (docs/OUTBOX.md). In the program there is one place for each, after a fresh sign-in. Tests of
# `Outbox` play the owner, and no others do.
OWNER_TESTS = "OutboxTests/"
OWNER_PLACE = "PhotonMail/People/OwnerDecisions.swift"
# `approve` of anything but a case with that name. The outbox's takes a proof without a label.
APPROVE = re.compile(r"\.\s*approve\b(?!\s*\(\s*(?:message|to)\s*:)")
CASE = re.compile(r"(?:[,(=:\[]|\bcase|\breturn)\s*$")
RESUME = r"\bresume\b(?!\s*\(\s*(?:returning|throwing|with)\s*:)"


def owner_problems(files):
    """Uses of what is only for the owner in `files`, a dictionary of path below Sources/ or Tests/ to text."""
    problems = []
    for path, text in sorted(files.items()):
        if path.startswith(OWNER_TESTS):
            continue
        code = without_comments(text)
        resume = RESUME
        if path == OWNER_PLACE:
            # Each once, and nothing else about them.
            for once in (r"\boutbox\.approve\(OwnerProof\(", r"\btry await ledger\.resume\(\)"):
                code = re.sub(once, "", code, count=1)
        if path.startswith("Outbox/"):
            # Its own declarations. The ledger's records and commands have a `resume` too, with arguments.
            for known in (r"\bstruct OwnerProof\b", r"\bconsuming OwnerProof\b", r"\bfunc resume\(\)", r"\bfile\.resume\(\)"):
                code = re.sub(known, "", code)
            resume = r"\bresume\s*\(\s*\)|\bledger\s*\.\s*resume\b"
        if re.search(r"\bOwnerProof\b", code):
            problems.append(f"{path}: only the owner's approval may make an OwnerProof")
        elif any(not CASE.search(code[:found.start()]) for found in APPROVE.finditer(code)):
            problems.append(f"{path}: only the owner's approval may approve a message")
        # MailTestSupport can't reach the ledger, and its clock resumes continuations.
        if re.search(resume, code) and not path.startswith("MailTestSupport/"):
            problems.append(f"{path}: only the owner may resume sending")
    return problems


# Only what `SignIn` of PhotonHTTP hands over after a fresh sign-in becomes a `FreshSignIn`, and only in its own file
# (docs/SIGNING-IN.md). The compiler keeps its initializer private.
FRESH = "PhotonMail/People/FreshSignIn.swift"
SITE = "PhotonMail/People/PeopleSite.swift"


def approval_problems(files):
    """Places in `files`, a dictionary of path below Sources/ to text, that touch the approvals of PhotonHTTP."""
    problems = []
    for path, text in sorted(files.items()):
        code = without_comments(text)
        if path == FRESH:
            if re.findall(r"^.*\binit\b.*$", code, re.M) != ["    private init?(_ approval: Approval) {"]:
                problems.append(f"{path}: a FreshSignIn must have one initializer, a private one that needs an Approval")
            if re.search(r"\bextension\b|\bApproval\s*(?:\.\s*init\s*)?\(", code):
                problems.append(f"{path}: only PhotonHTTP may make an Approval")
            continue
        if path == SITE:
            code = re.sub(r"\bapproved: FreshSignIn\.receiver\(at: people\.now\) \{", "", code, count=1)
        if "OpenIDConnect" in code and re.search(r"(?<!\.)\bApproval\b|\bapproved\s*:|OpenIDConnect\s*\.\s*Approval", code):
            problems.append(f"{path}: only {FRESH} may use an Approval")
        if re.search(r"\brequestApproval\b|\bFreshSignIn\s*\.\s*receiver\b|\bextension\s+FreshSignIn\b", code):
            problems.append(f"{path}: only {FRESH} may ask for a fresh sign-in, and only {SITE} may receive one")
    return problems


# A new send ledger has the whole budget, so only the owner's command may make one (docs/SEND-LEDGER.md).
LEDGER_MAKERS = {
    r"\bSendLedger\s*\.\s*create\b": "PhotonMail/Sending/LedgerSetup.swift",
    r"\bLedgerSetup\s*\.\s*create\b": "PhotonMailCommand/CreateLedgerCommand.swift",
    r"\bCreateLedgerCommand\b": "PhotonMailCommand/PhotonMailCommand.swift",
}


def ledger_problems(files):
    """Places in `files`, a dictionary of path below Sources/ to text, that could make a new ledger by themselves."""
    problems = []
    for path, text in sorted(files.items()):
        code = without_comments(text)
        for pattern, allowed in LEDGER_MAKERS.items():
            count = len(re.findall(pattern, code))
            declares = path == "PhotonMailCommand/CreateLedgerCommand.swift" and "CreateLedger" in pattern
            if count > (1 if path == allowed or declares else 0):
                problems.append(f"{path}: only the owner's command may make a send ledger")
    return problems


def waiting_problems(files):
    """Loops in `files`, a dictionary of path below Tests/ to text, that go on after the test's time limit."""
    problems = []
    for path, text in sorted(files.items()):
        for number, line in enumerate(text.split("\n"), 1):
            code = re.sub(r"//.*", "", line)
            # A few turns are fine: `for _ in 0..<50 { await Task.yield() }`.
            if re.search(r"\bTask\s*\.\s*yield\b", code) and not re.search(r"\bfor \w+ in [^{]*\{ await Task\.yield\(\) \}", code):
                problems.append(f"{path}:{number}: use `try await pause()`, because a loop that only yields never ends")
    return problems


IMPORT = re.compile(
    r"^\s*(?:@\w+(?:\([^)]*\))?\s+)*(?:(?:public|package|internal|fileprivate|private)\s+)?"
    r"import\s+(?:(?:struct|class|enum|protocol|func|var|let|typealias)\s+)?(\w+)", re.M)


def package_problems(package):
    """Problems in the output of `swift package dump-package`."""
    problems = []
    for dependency in package["dependencies"]:
        for source in dependency.values():
            for item in source:
                if item["identity"] != "photonhttp":
                    problems.append(f"package dependency not allowed: {item['identity']}")

    edges, kinds = {}, {}
    for target in package["targets"]:
        kinds[target["name"]] = target["type"]
        edges[target["name"]] = {next(iter(d.values()))[0] for d in target["dependencies"]}

    def reachable(name):
        found, todo = set(), [name]
        while todo:
            for dependency in edges.get(todo.pop(), ()):
                if dependency not in found:
                    found.add(dependency)
                    todo.append(dependency)
        return found

    for name, banned in UNREACHABLE.items():
        if name not in edges:
            problems.append(f"target {name} is missing; update check_rules.py if it was renamed")
        for other in sorted(reachable(name) & banned):
            problems.append(f"{name} must not depend on {other}")
    for name, dependencies in edges.items():
        if kinds[name] == "test":
            continue
        if "SMTP" in dependencies and name != "PhotonMail":
            problems.append(f"only PhotonMail may depend on SMTP, not {name}")
        if "OpenIDConnect" in dependencies and name != "PhotonMail":
            problems.append(f"only PhotonMail may sign people in, not {name}")
        if "MailTestSupport" in dependencies or ("HTTPTestSupport" in dependencies and name != "MailTestSupport"):
            problems.append(f"{name} ships and must not depend on test support")
    for product in package["products"]:
        if "MailTestSupport" in product["targets"]:
            problems.append(f"product {product['name']} must not contain MailTestSupport")
    return problems


def source_problems(files):
    """Problems in `files`, a dictionary of path below Sources/ to text."""
    problems = []
    for path, text in sorted(files.items()):
        code = without_comments(text)
        target = path.split("/")[0]
        if target in ALLOWED_IMPORTS:
            for module in sorted(set(IMPORT.findall(code)) - ALLOWED_IMPORTS[target]):
                problems.append(f"{path}: {target} must not import {module}")
        for pattern, reason in FORBIDDEN_CODE.items():
            if re.search(pattern, code):
                problems.append(f"{path}: {reason}")
    return problems


def test_run_problems(output, test_targets):
    """Problems in the output of `swift test`, which has one summary per test target."""
    runs = [int(n) for n in re.findall(r"Test run with (\d+) tests? .*passed", output)]
    problems = []
    if len(runs) != test_targets:
        problems.append(f"{len(runs)} test targets passed, expected {test_targets}")
    if 0 in runs:
        problems.append("a test target ran no tests")
    skipped = re.findall(r"Test (\S+) skipped", output)
    if skipped:
        problems.append("skipped tests: " + ", ".join(sorted(set(skipped))))
    return problems
